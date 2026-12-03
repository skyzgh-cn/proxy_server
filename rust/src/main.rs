use std::convert::Infallible;
use std::io;
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;

use base64::Engine;
use futures_util::stream::unfold;
use http_body_util::combinators::UnsyncBoxBody;
use http_body_util::{BodyExt, Full, StreamBody};
use hyper::body::{Bytes, Frame, Incoming};
use hyper::header::{HeaderMap, HeaderValue, PROXY_AUTHENTICATE, PROXY_AUTHORIZATION};
use hyper::server::conn::http1;
use hyper::service::service_fn;
use hyper::{Method, Request, Response, StatusCode, Uri};
use hyper_util::rt::TokioIo;
use serde::Deserialize;
use tokio::net::{TcpListener, TcpStream};

const DEFAULT_PORT: &str = ":61055";
const DEFAULT_USERNAME: &str = "username";
const DEFAULT_PASSWORD: &str = "password";
const DEFAULT_TIMEOUT_SECONDS: u64 = 30;

const SKIP_HEADERS: &[&str] = &[
    "connection",
    "proxy-connection",
    "proxy-authenticate",
    "proxy-authorization",
    "te",
    "trailers",
    "upgrade",
    "keep-alive",
    "transfer-encoding",
    "content-length",
    "host",
];

type ProxyBody = UnsyncBoxBody<Bytes, io::Error>;

macro_rules! plog {
    ($($arg:tt)*) => {
        println!(
            "[PROXY] {} {}",
            chrono::Local::now().format("%Y-%m-%d %H:%M:%S"),
            format_args!($($arg)*)
        )
    };
}

#[derive(Clone, Deserialize)]
struct Config {
    #[serde(default)]
    port: String,
    #[serde(default)]
    username: String,
    #[serde(default)]
    password: String,
    #[serde(default)]
    timeout_seconds: u64,
}

impl Default for Config {
    fn default() -> Self {
        Self {
            port: DEFAULT_PORT.to_string(),
            username: DEFAULT_USERNAME.to_string(),
            password: DEFAULT_PASSWORD.to_string(),
            timeout_seconds: DEFAULT_TIMEOUT_SECONDS,
        }
    }
}

fn load_config() -> Config {
    let mut config = match std::fs::read_to_string("proxy_config.json") {
        Ok(text) => match serde_json::from_str::<Config>(&text) {
            Ok(config) => {
                plog!("成功加载配置文件: proxy_config.json");
                config
            }
            Err(err) => {
                plog!("解析配置文件失败: {}，使用默认配置", err);
                Config::default()
            }
        },
        Err(err) => {
            plog!("读取配置文件失败: {}，使用默认配置", err);
            Config::default()
        }
    };

    if config.port.trim().is_empty() {
        config.port = DEFAULT_PORT.to_string();
    }
    if config.username.is_empty() {
        config.username = DEFAULT_USERNAME.to_string();
    }
    if config.password.is_empty() {
        config.password = DEFAULT_PASSWORD.to_string();
    }
    if config.timeout_seconds == 0 {
        config.timeout_seconds = DEFAULT_TIMEOUT_SECONDS;
    }

    config
}

fn listen_addr(port: &str) -> SocketAddr {
    let port = port.trim();
    let candidate = if let Some(rest) = port.strip_prefix(':') {
        format!("0.0.0.0:{}", rest)
    } else if port.contains(':') {
        port.to_string()
    } else {
        format!("0.0.0.0:{}", port)
    };

    candidate
        .parse()
        .unwrap_or_else(|_| "0.0.0.0:61055".parse().expect("默认监听地址无效"))
}

fn full(bytes: impl Into<Bytes>) -> ProxyBody {
    Full::new(bytes.into())
        .map_err(|never| match never {})
        .boxed_unsync()
}

struct Proxy {
    config: Arc<Config>,
    client: reqwest::Client,
}

impl Proxy {
    async fn handle(&self, req: Request<Incoming>, peer: SocketAddr) -> Response<ProxyBody> {
        if req.method() == Method::CONNECT {
            self.handle_connect(req, peer).await
        } else {
            self.handle_http(req, peer).await
        }
    }

    fn authenticate<B>(&self, req: &Request<B>) -> bool {
        let Some(value) = req.headers().get(PROXY_AUTHORIZATION) else {
            return false;
        };
        let Ok(auth) = value.to_str() else {
            return false;
        };
        let Some(encoded) = auth.strip_prefix("Basic ") else {
            return false;
        };
        let Ok(decoded) = base64::engine::general_purpose::STANDARD.decode(encoded.trim()) else {
            return false;
        };
        let Ok(credentials) = String::from_utf8(decoded) else {
            return false;
        };
        match credentials.split_once(':') {
            Some((username, password)) => {
                username == self.config.username && password == self.config.password
            }
            None => false,
        }
    }

    async fn handle_connect(&self, mut req: Request<Incoming>, peer: SocketAddr) -> Response<ProxyBody> {
        if !self.authenticate(&req) {
            plog!("认证失败: {}", peer);
            return unauthorized();
        }

        let authority = req
            .uri()
            .authority()
            .map(|authority| authority.to_string())
            .or_else(|| {
                req.headers()
                    .get(hyper::header::HOST)
                    .and_then(|value| value.to_str().ok())
                    .map(str::to_string)
            });

        let Some(authority) = authority else {
            return bad_request("缺少 CONNECT 目标地址");
        };

        let target_addr = if authority.contains(':') {
            authority
        } else {
            format!("{}:443", authority)
        };

        plog!("处理CONNECT请求: {} <- {}", target_addr, peer);

        let timeout = Duration::from_secs(self.config.timeout_seconds);
        let target_conn = match tokio::time::timeout(timeout, TcpStream::connect(&target_addr)).await
        {
            Ok(Ok(conn)) => conn,
            Ok(Err(err)) => {
                plog!("连接目标服务器失败 {}: {}", target_addr, err);
                return bad_gateway();
            }
            Err(_) => {
                plog!("连接目标服务器超时: {}", target_addr);
                return bad_gateway();
            }
        };

        let _ = target_conn.set_nodelay(true);

        tokio::spawn(async move {
            match hyper::upgrade::on(&mut req).await {
                Ok(upgraded) => {
                    let mut client_conn = TokioIo::new(upgraded);
                    let mut target_conn = target_conn;
                    if let Err(err) =
                        tokio::io::copy_bidirectional(&mut client_conn, &mut target_conn).await
                    {
                        plog!("数据转发结束: {}", err);
                    }
                }
                Err(err) => plog!("连接升级失败: {}", err),
            }
        });

        Response::new(full(Bytes::new()))
    }

    async fn handle_http(&self, req: Request<Incoming>, peer: SocketAddr) -> Response<ProxyBody> {
        if !self.authenticate(&req) {
            plog!("认证失败: {}", peer);
            return unauthorized();
        }

        let (parts, body) = req.into_parts();

        let Some(target_url) = build_target_url(&parts.uri, &parts.headers) else {
            return bad_request("无法解析目标地址");
        };

        plog!("处理HTTP请求: {} {} <- {}", parts.method, target_url, peer);

        let body_bytes = match body.collect().await {
            Ok(collected) => collected.to_bytes(),
            Err(err) => {
                plog!("读取请求体失败: {}", err);
                return bad_request("读取请求体失败");
            }
        };

        let mut request = self.client.request(parts.method.clone(), target_url.as_str());
        for (name, value) in parts.headers.iter() {
            if !should_skip_header(name.as_str()) {
                request = request.header(name.clone(), value.clone());
            }
        }

        let upstream = match request.body(body_bytes.to_vec()).send().await {
            Ok(response) => response,
            Err(err) => {
                plog!("请求失败: {}", err);
                return bad_gateway();
            }
        };

        let status = upstream.status();
        let mut response = Response::builder().status(status.as_u16());

        for (name, value) in upstream.headers().iter() {
            if should_skip_header(name.as_str()) {
                continue;
            }
            response = response.header(name.clone(), value.clone());
        }

        let stream = unfold(upstream, |mut upstream| async move {
            match upstream.chunk().await {
                Ok(Some(chunk)) => Some((
                    Ok::<_, io::Error>(Frame::data(chunk)),
                    upstream,
                )),
                Ok(None) => None,
                Err(err) => Some((
                    Err(io::Error::new(io::ErrorKind::Other, err)),
                    upstream,
                )),
            }
        });

        let body = StreamBody::new(stream).boxed_unsync();

        match response.body(body) {
            Ok(response) => response,
            Err(err) => {
                plog!("构建响应失败: {}", err);
                internal_error()
            }
        }
    }
}

fn build_target_url(uri: &Uri, headers: &HeaderMap) -> Option<String> {
    if uri.scheme().is_some() {
        return Some(uri.to_string());
    }

    let host = headers.get(hyper::header::HOST)?.to_str().ok()?;
    let path = uri
        .path_and_query()
        .map(|path| path.as_str())
        .unwrap_or("/");

    Some(format!("http://{}{}", host, path))
}

fn should_skip_header(name: &str) -> bool {
    SKIP_HEADERS
        .iter()
        .any(|skip| skip.eq_ignore_ascii_case(name))
}

fn unauthorized() -> Response<ProxyBody> {
    Response::builder()
        .status(StatusCode::PROXY_AUTHENTICATION_REQUIRED)
        .header(
            PROXY_AUTHENTICATE,
            HeaderValue::from_static("Basic realm=\"Proxy\""),
        )
        .body(full("Proxy Authentication Required"))
        .expect("构建认证响应失败")
}

fn bad_request(message: &str) -> Response<ProxyBody> {
    Response::builder()
        .status(StatusCode::BAD_REQUEST)
        .body(full(message.to_string()))
        .expect("构建错误响应失败")
}

fn bad_gateway() -> Response<ProxyBody> {
    Response::builder()
        .status(StatusCode::BAD_GATEWAY)
        .body(full("Bad Gateway"))
        .expect("构建错误响应失败")
}

fn internal_error() -> Response<ProxyBody> {
    Response::builder()
        .status(StatusCode::INTERNAL_SERVER_ERROR)
        .body(full("Internal Server Error"))
        .expect("构建错误响应失败")
}

#[tokio::main]
async fn main() {
    plog!("正在启动代理服务器...");

    let config = load_config();
    let addr = listen_addr(&config.port);
    let username = config.username.clone();

    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(config.timeout_seconds))
        .redirect(reqwest::redirect::Policy::none())
        .no_proxy()
        .build()
        .unwrap_or_else(|err| {
            eprintln!("初始化 HTTP 客户端失败: {}", err);
            std::process::exit(1);
        });

    let proxy = Arc::new(Proxy {
        config: Arc::new(config),
        client,
    });

    let listener = match TcpListener::bind(addr).await {
        Ok(listener) => listener,
        Err(err) => {
            eprintln!("监听端口失败 {}: {}", addr, err);
            std::process::exit(1);
        }
    };

    plog!("代理服务器启动，监听端口 {}", addr);
    plog!("用户名: {}", username);
    plog!("状态: 代理认证已启用");

    loop {
        let (stream, peer) = match listener.accept().await {
            Ok(connection) => connection,
            Err(err) => {
                plog!("接受连接失败: {}", err);
                continue;
            }
        };

        let proxy = proxy.clone();
        tokio::spawn(async move {
            let service = service_fn(move |req| {
                let proxy = proxy.clone();
                async move { Ok::<_, Infallible>(proxy.handle(req, peer).await) }
            });

            if let Err(err) = http1::Builder::new()
                .serve_connection(TokioIo::new(stream), service)
                .with_upgrades()
                .await
            {
                plog!("连接处理结束: {}", err);
            }
        });
    }
}

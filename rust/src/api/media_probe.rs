use futures_util::StreamExt;
use md5::{Digest, Md5};
use percent_encoding::percent_decode_str;
use reqwest::header::{
    HeaderMap, HeaderValue, ACCEPT, ACCEPT_ENCODING, CONTENT_DISPOSITION, CONTENT_ENCODING,
    CONTENT_LENGTH, CONTENT_RANGE, CONTENT_TYPE, ETAG, IF_RANGE, LAST_MODIFIED, RANGE, USER_AGENT,
};
use reqwest::{Client, Method, RequestBuilder, StatusCode};
use std::fs::File;
use std::io::Read;
use std::net::IpAddr;
use std::time::{Duration, Instant};
use url::Url;

const DEFAULT_MAX_HASH_LENGTH: usize = 16 * 1024 * 1024;
const DEFAULT_TIMEOUT_SECONDS: u64 = 20;
const MAX_RANGE_REQUESTS: usize = 64;

#[derive(Clone, Debug)]
pub struct RustMediaProbeResult {
    pub file_name: String,
    pub file_size: i64,
    pub bytes_hashed: i32,
    pub hash: String,
}

pub async fn probe_remote_media(
    original_url: String,
    max_hash_length: Option<i32>,
    timeout_seconds: Option<i32>,
) -> Result<RustMediaProbeResult, String> {
    let original = Url::parse(&original_url).map_err(|error| format!("无效媒体URL: {error}"))?;
    if !matches!(original.scheme(), "http" | "https") {
        return Err(format!("不支持的媒体URL协议: {}", original.scheme()));
    }
    let max_hash_length = max_hash_length
        .unwrap_or(DEFAULT_MAX_HASH_LENGTH as i32)
        .max(1) as usize;
    let timeout = Duration::from_secs(
        timeout_seconds
            .unwrap_or(DEFAULT_TIMEOUT_SECONDS as i32)
            .max(1) as u64,
    );
    let credentials = credentials_from_url(&original);
    let mut sanitized = original.clone();
    let _ = sanitized.set_username("");
    let _ = sanitized.set_password(None);

    let mut client_builder = Client::builder().timeout(timeout);
    if should_bypass_proxy(original.host_str().unwrap_or_default()) {
        client_builder = client_builder.no_proxy();
    }
    let client = client_builder
        .build()
        .map_err(|error| format!("创建HTTP客户端失败: {error}"))?;
    let headers = common_headers();

    let mut resolved_file_name = None;
    let mut file_size = None;

    let head_request = apply_auth(
        client.head(sanitized.clone()).headers(headers.clone()),
        credentials.as_ref(),
    );
    if let Ok(response) = head_request.send().await {
        if response.status() == StatusCode::OK && is_media_response(response.headers()) {
            file_size = parse_positive_header(response.headers(), CONTENT_LENGTH);
            resolved_file_name = parse_content_disposition_file_name(response.headers());
        }
    }

    let mut sample = MediaSample::default();
    let mut expected = max_hash_length;
    let mut validator = ResponseValidator::default();
    let clock = Instant::now();

    // The server can cap responses below the requested range. Only continue
    // with an adjacent fragment of the same representation, under one budget.
    for _ in 0..MAX_RANGE_REQUESTS {
        let remaining = timeout
            .checked_sub(clock.elapsed())
            .ok_or_else(|| invalid_response("远程视频首段读取超时"))?;
        let mut request = client
            .get(sanitized.clone())
            .headers(headers.clone())
            .timeout(remaining)
            .header(RANGE, format!("bytes={}-{}", sample.len, expected - 1));
        if let Some(value) = validator.if_range() {
            request = request.header(IF_RANGE, value);
        }
        let response = apply_auth(request, credentials.as_ref())
            .send()
            .await
            .map_err(|error| transport_error("Range请求失败", error))?;
        let status = response.status();
        let partial = status == StatusCode::PARTIAL_CONTENT;
        if !partial && (status != StatusCode::OK || sample.len != 0) {
            return Err(invalid_response(&format!("HTTP {}", status.as_u16())));
        }
        if !is_media_response(response.headers()) {
            return Err(invalid_response("远程服务器返回了非媒体内容或压缩数据"));
        }
        let range = if partial {
            Some(parse_content_range(response.headers(), sample.len as i64)?)
        } else {
            None
        };
        if sample.len == 0 {
            validator = ResponseValidator::from_headers(response.headers());
            file_size = match range {
                Some(r) => r.total,
                None => parse_positive_header(response.headers(), CONTENT_LENGTH),
            }
            .or(file_size);
            resolved_file_name =
                parse_content_disposition_file_name(response.headers()).or(resolved_file_name);
        } else if !validator.matches(response.headers())
            || range
                .and_then(|r| r.total)
                .is_some_and(|n| Some(n) != file_size)
        {
            return Err(invalid_response("远程文件在读取过程中已更改"));
        }

        let left = max_hash_length - sample.len;
        let limit = range.map_or(left, |r| r.length.min(left as i64) as usize);
        let count = sample.read_fragment(response, limit).await?;
        if count == 0 || (partial && count != limit) || is_document(&sample.prefix) {
            return Err(invalid_response("远程视频片段不完整或返回了网页"));
        }
        if file_size.is_none() {
            file_size = if !partial && sample.len < max_hash_length {
                Some(sample.len as i64)
            } else {
                let remaining = timeout
                    .checked_sub(clock.elapsed())
                    .ok_or_else(|| invalid_response("远程视频首段读取超时"))?;
                fetch_file_size_via_propfind(
                    &client,
                    sanitized.clone(),
                    headers.clone(),
                    credentials.as_ref(),
                    remaining,
                )
                .await
            };
        }
        let size = file_size
            .filter(|value| *value > 0)
            .ok_or_else(|| invalid_response("无法确定远程视频的实际大小"))?;
        // Clamp before narrowing on 32-bit Android, including media over 4 GiB.
        expected = size.min(max_hash_length as i64) as usize;
        if sample.len > expected || range.is_some_and(|r| r.end >= size) {
            return Err(invalid_response("远程视频字节范围超出文件大小"));
        }
        if sample.len == expected {
            return Ok(RustMediaProbeResult {
                file_name: resolved_file_name.unwrap_or_else(|| extract_file_name(&original)),
                file_size: size,
                bytes_hashed: sample.len as i32,
                hash: format!("{:x}", sample.hasher.finalize()),
            });
        }
        if !partial {
            break;
        }
    }
    Err(invalid_response("远程视频首段不完整"))
}

fn transport_error(context: &str, error: reqwest::Error) -> String {
    if error.is_timeout() {
        invalid_response("远程视频首段读取超时")
    } else {
        format!("{context}: {}", error.without_url())
    }
}

#[derive(Default)]
struct MediaSample {
    hasher: Md5,
    len: usize,
    prefix: Vec<u8>,
}

impl MediaSample {
    async fn read_fragment(
        &mut self,
        response: reqwest::Response,
        limit: usize,
    ) -> Result<usize, String> {
        let mut stream = response.bytes_stream();
        let mut count = 0usize;
        while let Some(chunk) = stream.next().await {
            let chunk = chunk.map_err(|error| transport_error("读取媒体首段失败", error))?;
            let take = (limit - count).min(chunk.len());
            let preview = (512 - self.prefix.len()).min(take);
            self.prefix.extend_from_slice(&chunk[..preview]);
            self.hasher.update(&chunk[..take]);
            count += take;
            if count == limit {
                break;
            }
        }
        self.len += count;
        Ok(count)
    }
}

#[derive(Default)]
struct ResponseValidator {
    tag: Option<HeaderValue>,
    modified: Option<HeaderValue>,
}

impl ResponseValidator {
    fn from_headers(headers: &HeaderMap) -> Self {
        Self {
            tag: headers.get(ETAG).cloned(),
            modified: headers.get(LAST_MODIFIED).cloned(),
        }
    }

    fn if_range(&self) -> Option<&HeaderValue> {
        self.tag
            .as_ref()
            .filter(|v| !v.as_bytes().starts_with(b"W/"))
            .or(self.modified.as_ref())
    }

    fn matches(&self, headers: &HeaderMap) -> bool {
        self.tag
            .as_ref()
            .zip(headers.get(ETAG))
            .is_none_or(|(a, b)| a == b)
            && self
                .modified
                .as_ref()
                .zip(headers.get(LAST_MODIFIED))
                .is_none_or(|(a, b)| a == b)
    }
}

pub fn hash_file_head(file_path: String, max_bytes: Option<i32>) -> Result<String, String> {
    let max_bytes = max_bytes.unwrap_or(DEFAULT_MAX_HASH_LENGTH as i32).max(1) as usize;
    let mut file =
        File::open(&file_path).map_err(|error| format!("打开文件失败 {file_path}: {error}"))?;
    let mut hasher = Md5::new();
    let mut buffer = vec![0u8; 256 * 1024];
    let mut remaining = max_bytes;
    while remaining > 0 {
        let read_size = buffer.len().min(remaining);
        let read = file
            .read(&mut buffer[..read_size])
            .map_err(|error| format!("读取文件失败 {file_path}: {error}"))?;
        if read == 0 {
            break;
        }
        hasher.update(&buffer[..read]);
        remaining -= read;
    }
    Ok(format!("{:x}", hasher.finalize()))
}

fn common_headers() -> HeaderMap {
    let mut headers = HeaderMap::new();
    headers.insert(USER_AGENT, HeaderValue::from_static("NipaPlay/1.0"));
    headers.insert(ACCEPT, HeaderValue::from_static("*/*"));
    headers.insert(ACCEPT_ENCODING, HeaderValue::from_static("identity"));
    headers
}

fn apply_auth(builder: RequestBuilder, credentials: Option<&(String, String)>) -> RequestBuilder {
    match credentials {
        Some((username, password)) => builder.basic_auth(username, Some(password)),
        None => builder,
    }
}

fn credentials_from_url(url: &Url) -> Option<(String, String)> {
    if url.username().is_empty() && url.password().is_none() {
        return None;
    }
    Some((
        percent_decode_str(url.username())
            .decode_utf8_lossy()
            .into_owned(),
        percent_decode_str(url.password().unwrap_or_default())
            .decode_utf8_lossy()
            .into_owned(),
    ))
}

fn parse_positive_header(headers: &HeaderMap, name: reqwest::header::HeaderName) -> Option<i64> {
    headers
        .get(name)
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.parse::<i64>().ok())
        .filter(|value| *value > 0)
}

fn invalid_response(reason: &str) -> String {
    // The Dart fallback can retry transport failures with the application's
    // proxy and trust settings. A definitive media response must not be retried.
    format!("远程媒体响应无效: {reason}")
}

fn is_media_response(headers: &HeaderMap) -> bool {
    if let Some(value) = headers.get(CONTENT_ENCODING) {
        if !value.as_bytes().eq_ignore_ascii_case(b"identity") {
            return false;
        }
    }
    let Some(value) = headers.get(CONTENT_TYPE).and_then(|v| v.to_str().ok()) else {
        return true;
    };
    let media_type = value
        .split(';')
        .next()
        .unwrap_or_default()
        .trim()
        .to_ascii_lowercase();
    !matches!(
        media_type.as_str(),
        "text/html" | "text/xml" | "application/xml" | "application/json" | "multipart/byteranges"
    ) && !media_type.ends_with("+xml")
        && !media_type.ends_with("+json")
}

#[derive(Clone, Copy)]
struct MediaRange {
    length: i64,
    end: i64,
    total: Option<i64>,
}

fn parse_content_range(headers: &HeaderMap, offset: i64) -> Result<MediaRange, String> {
    fn parse(value: &str) -> Option<i64> {
        value
            .bytes()
            .all(|b| b.is_ascii_digit())
            .then(|| value.parse().ok())
            .flatten()
    }
    let invalid = || invalid_response("远程视频字节范围无效");
    let value = headers
        .get(CONTENT_RANGE)
        .and_then(|v| v.to_str().ok())
        .ok_or_else(invalid)?;
    let (unit, range) = value
        .trim()
        .split_once(char::is_whitespace)
        .ok_or_else(invalid)?;
    let (bounds, total) = range.trim_start().split_once('/').ok_or_else(invalid)?;
    let (start, end) = bounds.split_once('-').ok_or_else(invalid)?;
    let end = parse(end).ok_or_else(invalid)?;
    if parse(start) != Some(offset) || end < offset {
        return Err(invalid());
    }
    let length = end.checked_add(1).ok_or_else(invalid)? - offset;
    let total = if total == "*" {
        None
    } else {
        Some(parse(total).ok_or_else(invalid)?)
    };
    if !unit.eq_ignore_ascii_case("bytes")
        || total.is_some_and(|n| n <= end)
        || (headers.contains_key(CONTENT_LENGTH)
            && parse_positive_header(headers, CONTENT_LENGTH) != Some(length))
    {
        return Err(invalid());
    }
    Ok(MediaRange { length, end, total })
}

fn is_document(prefix: &[u8]) -> bool {
    let prefix = prefix
        .strip_prefix(b"\xef\xbb\xbf")
        .unwrap_or(prefix)
        .trim_ascii_start();
    [b"<!doctype html".as_slice(), b"<html", b"<?xml"]
        .iter()
        .any(|tag| {
            prefix
                .get(..tag.len())
                .is_some_and(|p| p.eq_ignore_ascii_case(tag))
        })
}

fn parse_content_disposition_file_name(headers: &HeaderMap) -> Option<String> {
    let disposition = headers.get(CONTENT_DISPOSITION)?.to_str().ok()?;
    for part in disposition.split(';').map(str::trim) {
        let lower = part.to_ascii_lowercase();
        if lower.starts_with("filename*=") {
            let raw = strip_quotes(part.split_once('=')?.1.trim());
            let encoded = raw.split_once("''").map(|(_, value)| value).unwrap_or(raw);
            let decoded = percent_decode_str(encoded)
                .decode_utf8_lossy()
                .trim()
                .to_string();
            if !decoded.is_empty() {
                return Some(decoded);
            }
        }
    }
    for part in disposition.split(';').map(str::trim) {
        if part.to_ascii_lowercase().starts_with("filename=") {
            let value = strip_quotes(part.split_once('=')?.1.trim()).trim();
            if !value.is_empty() {
                return Some(value.to_string());
            }
        }
    }
    None
}

fn strip_quotes(value: &str) -> &str {
    if value.len() >= 2
        && ((value.starts_with('"') && value.ends_with('"'))
            || (value.starts_with('\'') && value.ends_with('\'')))
    {
        &value[1..value.len() - 1]
    } else {
        value
    }
}

async fn fetch_file_size_via_propfind(
    client: &Client,
    url: Url,
    mut headers: HeaderMap,
    credentials: Option<&(String, String)>,
    timeout: Duration,
) -> Option<i64> {
    headers.insert("depth", HeaderValue::from_static("0"));
    headers.insert(
        CONTENT_TYPE,
        HeaderValue::from_static("application/xml; charset=utf-8"),
    );
    let method = Method::from_bytes(b"PROPFIND").ok()?;
    let request = apply_auth(
        client
            .request(method, url)
            .timeout(timeout)
            .headers(headers)
            .body("<?xml version=\"1.0\" encoding=\"utf-8\" ?><D:propfind xmlns:D=\"DAV:\"><D:prop><D:getcontentlength/></D:prop></D:propfind>"),
        credentials,
    );
    let response = request.send().await.ok()?;
    if !response.status().is_success() {
        return None;
    }
    let mut buffer = Vec::new();
    let mut stream = response.bytes_stream();
    while let Some(chunk) = stream.next().await {
        let chunk = chunk.ok()?;
        if buffer.len() + chunk.len() > 1024 * 1024 {
            return None;
        }
        buffer.extend_from_slice(&chunk);
    }
    let body = String::from_utf8_lossy(&buffer);
    let capture =
        regex::Regex::new(r"(?is)<(?:[A-Za-z0-9_-]+:)?getcontentlength[^>]*>\s*(\d+)\s*</")
            .ok()?
            .captures(&body)?;
    capture.get(1)?.as_str().parse::<i64>().ok()
}

fn extract_file_name(url: &Url) -> String {
    for key in ["path", "filePath", "file"] {
        if let Some((_, value)) = url.query_pairs().find(|(name, _)| name == key) {
            let candidate = value
                .rsplit(['/', '\\'])
                .find(|segment| !segment.trim().is_empty())
                .unwrap_or_default()
                .trim();
            if !candidate.is_empty() {
                return candidate.to_string();
            }
        }
    }
    url.path_segments()
        .and_then(|segments| segments.filter(|segment| !segment.is_empty()).next_back())
        .filter(|value| !value.is_empty())
        .map(|name| percent_decode_str(name).decode_utf8_lossy().into_owned())
        .unwrap_or_else(|| "video".to_owned())
}

fn should_bypass_proxy(host: &str) -> bool {
    if host.eq_ignore_ascii_case("localhost") || host.ends_with(".local") {
        return true;
    }
    let Ok(ip) = host.parse::<IpAddr>() else {
        return false;
    };
    match ip {
        IpAddr::V4(ip) => ip.is_private() || ip.is_loopback(),
        IpAddr::V6(ip) => ip.is_loopback() || (ip.segments()[0] & 0xfe00) == 0xfc00,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{BufRead, BufReader, Write};
    use std::net::{TcpListener, TcpStream};
    use std::thread;

    fn run_fixture(
        responses: Vec<String>,
        limit: i32,
    ) -> (Result<RustMediaProbeResult, String>, Vec<String>) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let server = thread::spawn(move || {
            let mut requests = Vec::new();
            for response in responses {
                let (mut socket, _) = listener.accept().unwrap();
                socket
                    .set_read_timeout(Some(Duration::from_secs(3)))
                    .unwrap();
                let headers = BufReader::new(&socket)
                    .lines()
                    .map_while(Result::ok)
                    .take_while(|s| !s.is_empty())
                    .collect::<Vec<_>>();
                if headers.is_empty() {
                    break;
                }
                requests.push(headers.join("\n").to_ascii_lowercase());
                socket.write_all(response.as_bytes()).unwrap();
            }
            requests
        });
        let runtime = tokio::runtime::Runtime::new().unwrap();
        let result = runtime.block_on(probe_remote_media(
            format!("http://{address}/%E5%BD%B1%E7%89%87.mkv?key=example"),
            Some(limit),
            Some(3),
        ));
        // An early client failure should fail the assertion, never block accept().
        drop(TcpStream::connect(address));
        (result, server.join().unwrap())
    }

    fn probe_fixture(head: &str, reply: &str, limit: i32) -> Result<RustMediaProbeResult, String> {
        run_fixture(vec![head.to_owned(), reply.to_owned()], limit).0
    }

    fn fragment(start: usize, tag: &str, data: &str) -> String {
        format!("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes {start}-{}/6\r\nETag: \"{tag}\"\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{data}",start+1)
    }

    #[test]
    fn caps_ranges_at_the_sample_end_and_checks_version() {
        let (result, requests) = run_fixture(
            vec![
                NO_HEAD.into(),
                fragment(0, "first", "ab"),
                fragment(2, "first", "cd"),
                fragment(4, "first", "ef"),
            ],
            16,
        );
        let result = result.unwrap();
        assert_eq!(result.hash, "e80b5017098950fc58aad83c8c14978e");
        assert_eq!(result.bytes_hashed, 6);
        assert_eq!(requests.len(), 4);
        assert!(requests[1].contains("range: bytes=0-15"));
        assert!(requests[2].contains("range: bytes=2-5"));
        assert!(requests[3].contains("range: bytes=4-5"));
        assert!(requests[2].contains("if-range: \"first\""));
        for invalid in [fragment(2, "second", "cd"), fragment(1, "first", "bc")] {
            let (result, requests) = run_fixture(
                vec![NO_HEAD.into(), fragment(0, "first", "ab"), invalid],
                16,
            );
            assert!(result.unwrap_err().starts_with("远程媒体响应无效"));
            assert_eq!(requests.len(), 3);
        }
    }

    const NO_HEAD: &str =
        "HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";

    #[test]
    fn rejects_http_errors_and_non_media_responses() {
        for response in [
            "404 Not Found\r\nContent-Length: 6\r\n\r\nabcdef",
            "500 Internal Server Error\r\nContent-Length: 6\r\n\r\nabcdef",
            "200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: 6\r\n\r\nabcdef",
            "200 OK\r\nContent-Length: 6\r\n\r\n<HTML>",
            "200 OK\r\nContent-Encoding: gzip\r\nContent-Length: 6\r\n\r\nabcdef",
        ] {
            let result = probe_fixture(NO_HEAD, &format!("HTTP/1.1 {response}"), 16);
            let error = result.unwrap_err();
            assert!(error.starts_with("远程媒体响应无效"));
            assert!(!error.contains("key=example"));
        }
    }

    #[test]
    fn rejects_misaligned_or_unverifiable_fragments() {
        for range in [
            "bytes 6-11/12",
            "bytes 0-5/4",
            "bytes 0-3/6",
            "bytes 0-5/*",
            "bogus/6",
        ] {
            let reply = format!("HTTP/1.1 206 Partial Content\r\nContent-Length: 6\r\nContent-Range: {range}\r\n\r\nabcdef");
            let error = probe_fixture(NO_HEAD, &reply, 16).unwrap_err();
            assert!(error.starts_with("远程媒体响应无效"));
        }
    }

    #[test]
    fn range_total_supersedes_stale_head_and_decodes_filename() {
        let result = probe_fixture(
            "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n",
            "HTTP/1.1 206 Partial Content\r\nContent-Length: 6\r\nContent-Range: bytes 0-5/6\r\n\r\nabcdef",
            16,
        ).unwrap();
        assert_eq!(result.file_name, "影片.mkv");
        assert_eq!(result.file_size, 6);
        assert_eq!(result.bytes_hashed, 6);
        assert_eq!(result.hash, "e80b5017098950fc58aad83c8c14978e");
    }

    #[test]
    fn valid_full_response_hashes_only_the_requested_prefix() {
        let result = probe_fixture(
            NO_HEAD,
            "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nabcdef",
            3,
        )
        .unwrap();
        assert_eq!(result.file_size, 6);
        assert_eq!(result.bytes_hashed, 3);
        assert_eq!(result.hash, "900150983cd24fb0d6963f7d28e17f72");
    }

    #[test]
    fn hashes_only_requested_file_prefix() {
        let path = std::env::temp_dir().join(format!("nipaplay-md5-{}", std::process::id()));
        let mut file = File::create(&path).unwrap();
        file.write_all(b"abcdef").unwrap();
        drop(file);
        let hash = hash_file_head(path.to_string_lossy().into_owned(), Some(3)).unwrap();
        assert_eq!(hash, "900150983cd24fb0d6963f7d28e17f72");
        let _ = std::fs::remove_file(path);
    }

    #[test]
    fn probes_range_response_without_returning_media_bytes() {
        let result = probe_fixture(
            "HTTP/1.1 200 OK\r\nContent-Length: 6\r\nContent-Disposition: attachment; filename=episode.mkv\r\nConnection: close\r\n\r\n",
            "HTTP/1.1 206 Partial Content\r\nContent-Length: 6\r\nContent-Range: bytes 0-5/6\r\nConnection: close\r\n\r\nabcdef",
            16,
        ).unwrap();
        assert_eq!(result.file_name, "episode.mkv");
        assert_eq!(result.file_size, 6);
        assert_eq!(result.bytes_hashed, 6);
        assert_eq!(result.hash, "e80b5017098950fc58aad83c8c14978e");
    }
}

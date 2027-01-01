use anyhow::{anyhow, Result};
use std::collections::HashMap;
use std::io::{Read, Write};
use std::net::{Ipv4Addr, Shutdown, SocketAddr, TcpListener, TcpStream, UdpSocket};
use std::os::unix::fs::FileExt;
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

const TRANSFER_PORT: u16 = 53318;
const DISCOVERY_PORT: u16 = 53317;
const MULTICAST_ADDR: Ipv4Addr = Ipv4Addr::new(224, 0, 0, 167);
const PARALLEL_STREAMS: usize = 4;
const DISK_BATCH_SIZE: usize = 8 * 1024 * 1024;

static PAUSE_FLAG: AtomicBool = AtomicBool::new(false);
static CANCEL_FLAG: AtomicBool = AtomicBool::new(false);
static BEACON_RUNNING: AtomicBool = AtomicBool::new(false);
static LIVE_BYTES_DONE: AtomicU64 = AtomicU64::new(0);
static LIVE_BYTES_TOTAL: AtomicU64 = AtomicU64::new(0);
static LIVE_IS_RECEIVING: AtomicBool = AtomicBool::new(false);
static LIVE_START_MS: AtomicU64 = AtomicU64::new(0);

static ACTIVE_FILE_NAME: OnceLock<Mutex<String>> = OnceLock::new();
static ACTIVE_SOCKETS: OnceLock<Mutex<Vec<TcpStream>>> = OnceLock::new();
static EPOCH_REF: OnceLock<Instant> = OnceLock::new();

fn active_name_lock() -> &'static Mutex<String> {
    ACTIVE_FILE_NAME.get_or_init(|| Mutex::new(String::new()))
}

fn active_sockets_lock() -> &'static Mutex<Vec<TcpStream>> {
    ACTIVE_SOCKETS.get_or_init(|| Mutex::new(Vec::new()))
}

fn register_socket(s: &TcpStream) {
    if let Ok(cloned) = s.try_clone() {
        if let Ok(mut list) = active_sockets_lock().lock() {
            list.push(cloned);
        }
    }
}

fn clear_sockets() {
    if let Ok(mut list) = active_sockets_lock().lock() {
        list.clear();
    }
}

fn now_millis() -> u64 {
    let ref_time = EPOCH_REF.get_or_init(Instant::now);
    ref_time.elapsed().as_millis() as u64
}

#[derive(Debug, Clone)]
pub struct DiscoveredDevice {
    pub name: String,
    pub ip: String,
    pub port: u16,
    pub device_type: String,
}

#[derive(Debug, Clone)]
pub struct LiveProgress {
    pub file_name: String,
    pub bytes_done: u64,
    pub total_bytes: u64,
    pub percent: f64,
    pub speed_mbps: f64,
    pub is_receiving: bool,
}

#[derive(Debug, Clone)]
pub struct TransferResult {
    pub file_name: String,
    pub bytes_transferred: u64,
    pub speed_mbps: f64,
    pub duration_secs: f64,
    pub resumed_from_bytes: u64,
}

static KNOWN_PEERS: OnceLock<Mutex<HashMap<String, (DiscoveredDevice, Instant)>>> = OnceLock::new();

fn peers_map() -> &'static Mutex<HashMap<String, (DiscoveredDevice, Instant)>> {
    KNOWN_PEERS.get_or_init(|| Mutex::new(HashMap::new()))
}

#[flutter_rust_bridge::frb(init)]
pub fn init_app() {
    let _ = EPOCH_REF.get_or_init(Instant::now);
    flutter_rust_bridge::setup_default_user_utils();
}

pub fn set_transfer_paused(paused: bool) {
    PAUSE_FLAG.store(paused, Ordering::SeqCst);
}

// Instant 0.01s Socket-Shutdown Cancel from BOTH Sender & Receiver!
pub fn cancel_active_transfer() {
    CANCEL_FLAG.store(true, Ordering::SeqCst);
    PAUSE_FLAG.store(false, Ordering::SeqCst);
    LIVE_IS_RECEIVING.store(false, Ordering::Relaxed);
    if let Ok(mut list) = active_sockets_lock().lock() {
        for s in list.iter() {
            let _ = s.shutdown(Shutdown::Both);
        }
        list.clear();
    }
}

pub fn get_live_progress() -> LiveProgress {
    let done = LIVE_BYTES_DONE.load(Ordering::Relaxed);
    let total = LIVE_BYTES_TOTAL.load(Ordering::Relaxed);
    let is_recv = LIVE_IS_RECEIVING.load(Ordering::Relaxed);
    let start_ms = LIVE_START_MS.load(Ordering::Relaxed);
    let name = active_name_lock()
        .lock()
        .map(|g| g.clone())
        .unwrap_or_default();

    let pct = if total > 0 {
        (done as f64 / total as f64).clamp(0.0, 1.0)
    } else {
        0.0
    };

    let elapsed_secs = if start_ms > 0 {
        ((now_millis().saturating_sub(start_ms)) as f64 / 1000.0).max(0.05)
    } else {
        1.0
    };
    let speed = (done as f64 / (1024.0 * 1024.0)) / elapsed_secs;

    LiveProgress {
        file_name: name,
        bytes_done: done,
        total_bytes: total,
        percent: pct,
        speed_mbps: speed,
        is_receiving: is_recv,
    }
}

pub fn get_my_local_ip() -> Result<String> {
    if let Ok(ifaces) = if_addrs::get_if_addrs() {
        for iface in &ifaces {
            let n = iface.name.to_lowercase();
            if (n.contains("wlan") || n.contains("ap") || n == "en0") && !iface.is_loopback() {
                if let std::net::IpAddr::V4(v4) = iface.ip() {
                    let s = v4.to_string();
                    if !s.starts_with("192.0.0.") && !s.starts_with("127.") {
                        return Ok(s);
                    }
                }
            }
        }
        for iface in &ifaces {
            if !iface.is_loopback() {
                if let std::net::IpAddr::V4(v4) = iface.ip() {
                    let s = v4.to_string();
                    if (s.starts_with("192.168.") || s.starts_with("10.") || s.starts_with("172."))
                        && !s.starts_with("192.0.0.")
                    {
                        return Ok(s);
                    }
                }
            }
        }
    }
    Ok("127.0.0.1".to_string())
}

fn record_peer(ip_str: String, name: String, dev_type: String, port: u16, my_ip: &str) {
    if ip_str == my_ip || ip_str.starts_with("192.0.0.") || ip_str.starts_with("127.") {
        return;
    }
    if let Ok(mut map) = peers_map().lock() {
        map.insert(
            ip_str.clone(),
            (
                DiscoveredDevice {
                    name,
                    ip: ip_str,
                    port,
                    device_type: dev_type,
                },
                Instant::now(),
            ),
        );
    }
}

pub fn start_presence_beacon(device_name: String, device_type: String) -> Result<String> {
    let my_ip = get_my_local_ip()?;
    if BEACON_RUNNING.swap(true, Ordering::SeqCst) {
        return Ok(my_ip);
    }

    let name_udp = device_name.clone();
    let type_udp = device_type.clone();
    let name_tcp = device_name.clone();
    let type_tcp = device_type.clone();

    std::thread::spawn(move || {
        if let Ok(listener) = TcpListener::bind(format!("0.0.0.0:{}", DISCOVERY_PORT)) {
            for stream in listener.incoming().flatten() {
                let _ = stream.set_read_timeout(Some(Duration::from_millis(300)));
                let _ = stream.set_write_timeout(Some(Duration::from_millis(300)));
                let mut s = stream;
                let mut buf = [0u8; 256];
                if let Ok(n) = s.read(&mut buf) {
                    if let Ok(text) = std::str::from_utf8(&buf[..n]) {
                        let parts: Vec<&str> = text.trim().split('|').collect();
                        let cur_ip = get_my_local_ip().unwrap_or_default();
                        if parts.len() >= 4 && parts[0] == "FASTCOPY_WHO" {
                            let peer_ip = if parts.len() >= 5 && !parts[4].is_empty() {
                                parts[4].to_string()
                            } else {
                                s.peer_addr().map(|a| a.ip().to_string()).unwrap_or_default()
                            };
                            record_peer(
                                peer_ip,
                                parts[1].to_string(),
                                parts[2].to_string(),
                                parts[3].parse().unwrap_or(TRANSFER_PORT),
                                &cur_ip,
                            );
                        }
                        let reply = format!(
                            "FASTCOPY_HELLO|{}|{}|{}|{}",
                            name_tcp, type_tcp, TRANSFER_PORT, cur_ip
                        );
                        let _ = s.write_all(reply.as_bytes());
                    }
                }
            }
        }
    });

    std::thread::spawn(move || {
        let sock = match socket2::Socket::new(
            socket2::Domain::IPV4,
            socket2::Type::DGRAM,
            Some(socket2::Protocol::UDP),
        ) {
            Ok(s) => s,
            Err(_) => return,
        };
        let _ = sock.set_reuse_address(true);
        let _ = sock.set_broadcast(true);
        let addr: SocketAddr = format!("0.0.0.0:{}", DISCOVERY_PORT).parse().unwrap();
        if sock.bind(&addr.into()).is_err() {
            return;
        }
        let udp: UdpSocket = sock.into();
        let _ = udp.join_multicast_v4(&MULTICAST_ADDR, &Ipv4Addr::UNSPECIFIED);
        let _ = udp.set_read_timeout(Some(Duration::from_millis(300)));

        let mut buf = [0u8; 512];
        let mut last_announce = Instant::now() - Duration::from_secs(10);

        while BEACON_RUNNING.load(Ordering::SeqCst) {
            let cur_ip = get_my_local_ip().unwrap_or_default();
            let hello_msg = format!(
                "FASTCOPY_HELLO|{}|{}|{}|{}",
                name_udp, type_udp, TRANSFER_PORT, cur_ip
            );

            if last_announce.elapsed() >= Duration::from_millis(1200) {
                last_announce = Instant::now();
                let _ = udp.send_to(
                    hello_msg.as_bytes(),
                    SocketAddr::new(MULTICAST_ADDR.into(), DISCOVERY_PORT),
                );
                let _ = udp.send_to(
                    hello_msg.as_bytes(),
                    format!("255.255.255.255:{}", DISCOVERY_PORT),
                );
                if let Some(prefix) = cur_ip.rsplit_once('.').map(|(p, _)| p) {
                    let _ = udp.send_to(
                        hello_msg.as_bytes(),
                        format!("{}.255:{}", prefix, DISCOVERY_PORT),
                    );
                }
            }

            if let Ok((len, src)) = udp.recv_from(&mut buf) {
                if let Ok(text) = std::str::from_utf8(&buf[..len]) {
                    let parts: Vec<&str> = text.split('|').collect();
                    if parts.len() >= 4 && (parts[0] == "FASTCOPY_HELLO" || parts[0] == "FASTCOPY_WHO") {
                        let peer_ip = if parts.len() >= 5 && !parts[4].is_empty() {
                            parts[4].to_string()
                        } else {
                            src.ip().to_string()
                        };
                        record_peer(
                            peer_ip,
                            parts[1].to_string(),
                            parts[2].to_string(),
                            parts[3].parse().unwrap_or(TRANSFER_PORT),
                            &cur_ip,
                        );
                        if parts[0] == "FASTCOPY_WHO" {
                            let _ = udp.send_to(hello_msg.as_bytes(), src);
                        }
                    }
                }
            }
        }
    });

    Ok(my_ip)
}

pub fn scan_devices(_timeout_secs: u64) -> Result<Vec<DiscoveredDevice>> {
    let cur_ip = get_my_local_ip().unwrap_or_default();
    let my_name = if cfg!(target_os = "macos") {
        "MacBook"
    } else {
        "Android Device"
    };
    let my_type = if cfg!(target_os = "macos") {
        "macOS"
    } else {
        "Android"
    };
    let who_msg = format!(
        "FASTCOPY_WHO|{}|{}|{}|{}",
        my_name, my_type, TRANSFER_PORT, cur_ip
    );

    if let Some(prefix) = cur_ip.rsplit_once('.').map(|(p, _)| p.to_string()) {
        let mut handles = Vec::new();
        for batch in 0..4u8 {
            let p_clone = prefix.clone();
            let c_ip = cur_ip.clone();
            let msg_clone = who_msg.clone();
            handles.push(std::thread::spawn(move || {
                let start = batch * 64 + 1;
                let end = if batch == 3 { 254 } else { (batch + 1) * 64 };
                for host in start..=end {
                    let target_ip = format!("{}.{}", p_clone, host);
                    if target_ip == c_ip {
                        continue;
                    }
                    if let Ok(addr) = format!("{}:{}", target_ip, DISCOVERY_PORT).parse::<SocketAddr>() {
                        if let Ok(mut stream) = TcpStream::connect_timeout(&addr, Duration::from_millis(80)) {
                            let _ = stream.set_read_timeout(Some(Duration::from_millis(150)));
                            let _ = stream.write_all(msg_clone.as_bytes());
                            let mut buf = [0u8; 256];
                            if let Ok(n) = stream.read(&mut buf) {
                                if let Ok(reply) = std::str::from_utf8(&buf[..n]) {
                                    let parts: Vec<&str> = reply.trim().split('|').collect();
                                    if parts.len() >= 4 && parts[0] == "FASTCOPY_HELLO" {
                                        record_peer(
                                            target_ip,
                                            parts[1].to_string(),
                                            parts[2].to_string(),
                                            parts[3].parse().unwrap_or(TRANSFER_PORT),
                                            &c_ip,
                                        );
                                    }
                                }
                            }
                        }
                    }
                }
            }));
        }
        for h in handles {
            let _ = h.join();
        }
    }

    let mut active = Vec::new();
    if let Ok(mut map) = peers_map().lock() {
        map.retain(|_, (_, seen)| seen.elapsed() < Duration::from_secs(15));
        for (_, (dev, _)) in map.iter() {
            if dev.ip != cur_ip {
                active.push(dev.clone());
            }
        }
    }
    Ok(active)
}

fn tune_tcp_socket(stream: &TcpStream) {
    let _ = stream.set_nodelay(true);
    let sock_ka = socket2::SockRef::from(stream);
    let _ = sock_ka.set_keepalive(true);
    let _ = stream.set_read_timeout(None);
    let _ = stream.set_write_timeout(None);
    let sock_ref = socket2::SockRef::from(stream);
    let _ = sock_ref.set_recv_buffer_size(8 * 1024 * 1024);
    let _ = sock_ref.set_send_buffer_size(8 * 1024 * 1024);
}

pub async fn receive_single_file(save_dir: String) -> Result<TransferResult> {
    tokio::task::spawn_blocking(move || -> Result<TransferResult> {
        CANCEL_FLAG.store(false, Ordering::SeqCst);
        clear_sockets();

        let sock = socket2::Socket::new(
            socket2::Domain::IPV4,
            socket2::Type::STREAM,
            Some(socket2::Protocol::TCP),
        )?;
        sock.set_reuse_address(true)?;
        let _ = sock.set_recv_buffer_size(8 * 1024 * 1024);
        let addr: SocketAddr = format!("0.0.0.0:{}", TRANSFER_PORT).parse()?;
        sock.bind(&addr.into())?;
        sock.listen(32)?;
        let listener: TcpListener = sock.into();

        let (mut ctrl, _) = listener.accept()?;
        tune_tcp_socket(&ctrl);
        register_socket(&ctrl);

        let mut len_buf = [0u8; 4];
        ctrl.read_exact(&mut len_buf)?;
        let name_len = u32::from_be_bytes(len_buf) as usize;
        let mut name_buf = vec![0u8; name_len];
        ctrl.read_exact(&mut name_buf)?;
        let file_name = String::from_utf8(name_buf)?;

        let mut size_buf = [0u8; 8];
        ctrl.read_exact(&mut size_buf)?;
        let total_file_size = u64::from_be_bytes(size_buf);

        let mut sc_buf = [0u8; 4];
        ctrl.read_exact(&mut sc_buf)?;
        let stream_count = u32::from_be_bytes(sc_buf) as usize;

        if let Ok(mut g) = active_name_lock().lock() {
            *g = file_name.clone();
        }
        LIVE_BYTES_TOTAL.store(total_file_size, Ordering::Relaxed);
        LIVE_BYTES_DONE.store(0, Ordering::Relaxed);
        LIVE_IS_RECEIVING.store(true, Ordering::Relaxed);
        LIVE_START_MS.store(now_millis(), Ordering::Relaxed);

        let final_path = Path::new(&save_dir).join(&file_name);
        let part_path = Path::new(&save_dir).join(format!(".{}.fastcopy_tmp", file_name));

        let std_file = std::fs::OpenOptions::new()
            .create(true)
            .write(true)
            .truncate(true)
            .open(&part_path)?;
        let _ = std_file.set_len(total_file_size);
        let shared_file = Arc::new(std_file);

        ctrl.write_all(&[1u8])?;

        let start = Instant::now();
        let total_written = Arc::new(AtomicU64::new(0));
        let mut workers = Vec::new();

        for _ in 0..stream_count {
            let (mut data_stream, _) = listener.accept()?;
            tune_tcp_socket(&data_stream);
            register_socket(&data_stream);
            let file_clone = shared_file.clone();
            let written_clone = total_written.clone();

            workers.push(std::thread::spawn(move || -> Result<()> {
                let mut hdr = [0u8; 16];
                data_stream.read_exact(&mut hdr)?;
                let start_offset = u64::from_be_bytes(hdr[0..8].try_into().unwrap());
                let range_len = u64::from_be_bytes(hdr[8..16].try_into().unwrap());

                let mut pos = start_offset;
                let end_pos = start_offset + range_len;
                let mut buf = vec![0u8; DISK_BATCH_SIZE];
                let mut batch_start = pos;
                let mut fill = 0usize;

                while pos < end_pos {
                    if CANCEL_FLAG.load(Ordering::SeqCst) {
                        return Err(anyhow!("Cancelled"));
                    }
                    let to_read = (buf.len() - fill).min((end_pos - pos) as usize);
                    let n = data_stream.read(&mut buf[fill..fill + to_read])?;
                    if n == 0 {
                        break;
                    }
                    fill += n;
                    pos += n as u64;

                    let done = written_clone.fetch_add(n as u64, Ordering::Relaxed) + n as u64;
                    LIVE_BYTES_DONE.store(done, Ordering::Relaxed);

                    if fill == buf.len() || pos == end_pos {
                        file_clone.write_all_at(&buf[..fill], batch_start)?;
                        batch_start = pos;
                        fill = 0;
                    }
                }
                Ok(())
            }));
        }

        for w in workers {
            if let Err(e) = w.join().map_err(|_| anyhow!("Worker error"))? {
                LIVE_IS_RECEIVING.store(false, Ordering::Relaxed);
                clear_sockets();
                drop(shared_file);
                let _ = std::fs::remove_file(&part_path);
                return Err(e);
            }
        }

        LIVE_IS_RECEIVING.store(false, Ordering::Relaxed);
        let bytes_done = total_written.load(Ordering::SeqCst);
        drop(shared_file);

        if bytes_done == total_file_size && !CANCEL_FLAG.load(Ordering::SeqCst) {
            let _ = std::fs::rename(&part_path, &final_path);
            let _ = ctrl.write_all(&[200u8]);
        } else {
            let _ = std::fs::remove_file(&part_path);
            clear_sockets();
            return Err(anyhow!("Transfer cancelled"));
        }

        clear_sockets();
        let elapsed = start.elapsed().as_secs_f64().max(0.001);
        let speed_mbps = (bytes_done as f64 / (1024.0 * 1024.0)) / elapsed;

        Ok(TransferResult {
            file_name,
            bytes_transferred: bytes_done,
            speed_mbps,
            duration_secs: elapsed,
            resumed_from_bytes: 0,
        })
    })
    .await?
}

pub async fn send_file(target_ip: String, file_path: String) -> Result<TransferResult> {
    PAUSE_FLAG.store(false, Ordering::SeqCst);
    CANCEL_FLAG.store(false, Ordering::SeqCst);
    clear_sockets();

    tokio::task::spawn_blocking(move || -> Result<TransferResult> {
        let remote_addr: SocketAddr = format!("{}:{}", target_ip, TRANSFER_PORT).parse()?;
        let mut ctrl = {
            let mut connected = None;
            for _ in 0..5 {
                if let Ok(st) = TcpStream::connect_timeout(&remote_addr, Duration::from_secs(30)) {
                    connected = Some(st);
                    break;
                }
                std::thread::sleep(Duration::from_millis(250));
            }
            connected.ok_or_else(|| anyhow!("Unable to reach device (check Wi-Fi/Hotspot)"))?
        };
        tune_tcp_socket(&ctrl);
        register_socket(&ctrl);

        let path = Path::new(&file_path);
        let file_name = path
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("transfer.bin")
            .to_string();

        let std_in = std::fs::File::open(path)?;
        let file_size = std_in.metadata()?.len();
        let shared_in = Arc::new(std_in);

        if let Ok(mut g) = active_name_lock().lock() {
            *g = file_name.clone();
        }
        LIVE_BYTES_TOTAL.store(file_size, Ordering::Relaxed);
        LIVE_BYTES_DONE.store(0, Ordering::Relaxed);
        LIVE_IS_RECEIVING.store(false, Ordering::Relaxed);
        LIVE_START_MS.store(now_millis(), Ordering::Relaxed);

        let active_streams = if file_size < 16 * 1024 * 1024 {
            1
        } else {
            PARALLEL_STREAMS
        };

        let name_bytes = file_name.as_bytes();
        ctrl.write_all(&(name_bytes.len() as u32).to_be_bytes())?;
        ctrl.write_all(name_bytes)?;
        ctrl.write_all(&file_size.to_be_bytes())?;
        ctrl.write_all(&(active_streams as u32).to_be_bytes())?;

        let mut ready = [0u8; 1];
        ctrl.read_exact(&mut ready)?;
        if ready[0] != 1 {
            clear_sockets();
            return Err(anyhow!("Receiver busy"));
        }

        let start = Instant::now();
        let total_sent = Arc::new(AtomicU64::new(0));
        let chunk_per_stream = (file_size + active_streams as u64 - 1) / active_streams as u64;
        let mut workers = Vec::new();

        for idx in 0..active_streams {
            let start_offset = idx as u64 * chunk_per_stream;
            if start_offset >= file_size {
                break;
            }
            let range_len = (file_size - start_offset).min(chunk_per_stream);
            let addr_copy = remote_addr;
            let in_clone = shared_in.clone();
            let sent_clone = total_sent.clone();

            workers.push(std::thread::spawn(move || -> Result<()> {
                let mut stream = {
                    let mut connected = None;
                    for _ in 0..5 {
                        if let Ok(st) = TcpStream::connect_timeout(&addr_copy, Duration::from_secs(30)) {
                            connected = Some(st);
                            break;
                        }
                        std::thread::sleep(Duration::from_millis(250));
                    }
                    connected.ok_or_else(|| anyhow!("Stream handshake failed"))?
                };
                tune_tcp_socket(&stream);
                register_socket(&stream);

                let mut hdr = [0u8; 16];
                hdr[0..8].copy_from_slice(&start_offset.to_be_bytes());
                hdr[8..16].copy_from_slice(&range_len.to_be_bytes());
                stream.write_all(&hdr)?;

                let mut pos = start_offset;
                let end_pos = start_offset + range_len;
                let mut buf = vec![0u8; DISK_BATCH_SIZE];

                while pos < end_pos {
                    if CANCEL_FLAG.load(Ordering::SeqCst) {
                        return Err(anyhow!("Cancelled"));
                    }
                    while PAUSE_FLAG.load(Ordering::SeqCst) {
                        if CANCEL_FLAG.load(Ordering::SeqCst) {
                            return Err(anyhow!("Cancelled"));
                        }
                        std::thread::sleep(Duration::from_millis(80));
                    }
                    let to_read = ((end_pos - pos) as usize).min(buf.len());
                    in_clone.read_exact_at(&mut buf[..to_read], pos)?;
                    stream.write_all(&buf[..to_read])?;

                    pos += to_read as u64;
                    let done = sent_clone.fetch_add(to_read as u64, Ordering::Relaxed) + to_read as u64;
                    LIVE_BYTES_DONE.store(done, Ordering::Relaxed);
                }
                stream.flush()?;
                Ok(())
            }));
        }

        for w in workers {
            if let Err(e) = w.join().map_err(|_| anyhow!("Cancelled"))? {
                clear_sockets();
                return Err(e);
            }
        }

        let mut status = [0u8; 1];
        ctrl.read_exact(&mut status)?;
        clear_sockets();
        if status[0] != 200 {
            return Err(anyhow!("Cancelled by receiver"));
        }

        let elapsed = start.elapsed().as_secs_f64().max(0.001);
        let speed_mbps = (file_size as f64 / (1024.0 * 1024.0)) / elapsed;

        Ok(TransferResult {
            file_name,
            bytes_transferred: file_size,
            speed_mbps,
            duration_secs: elapsed,
            resumed_from_bytes: 0,
        })
    })
    .await?
}

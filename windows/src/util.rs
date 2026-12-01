//! 配置目录、token、日志、本机 IP

use std::fs::{self, OpenOptions};
use std::io::Write;
use std::net::{IpAddr, Ipv4Addr, UdpSocket};
use std::path::PathBuf;
use std::sync::{Mutex, OnceLock};

use windows_sys::Win32::Foundation::{ERROR_BUFFER_OVERFLOW, NO_ERROR};
use windows_sys::Win32::NetworkManagement::IpHelper::{
    GetAdaptersAddresses, GAA_FLAG_INCLUDE_GATEWAYS, GAA_FLAG_SKIP_ANYCAST, GAA_FLAG_SKIP_DNS_SERVER,
    GAA_FLAG_SKIP_MULTICAST, IF_TYPE_ETHERNET_CSMACD, IF_TYPE_IEEE80211, IF_TYPE_PROP_VIRTUAL,
    IF_TYPE_SOFTWARE_LOOPBACK, IF_TYPE_TUNNEL, IP_ADAPTER_ADDRESSES_LH,
};
use windows_sys::Win32::NetworkManagement::Ndis::IfOperStatusUp;
use windows_sys::Win32::Networking::WinSock::{AF_INET, SOCKADDR_IN};
use windows_sys::Win32::System::SystemInformation::GetLocalTime;

fn env_dir(var: &str) -> PathBuf {
    std::env::var_os(var).map(PathBuf::from).unwrap_or_else(|| PathBuf::from("."))
}

/// %APPDATA%\WatchBridge（token、证书）
pub fn config_dir() -> PathBuf {
    let d = env_dir("APPDATA").join("WatchBridge");
    let _ = fs::create_dir_all(&d);
    d
}

/// %LOCALAPPDATA%\WatchBridge（日志）
pub fn log_dir() -> PathBuf {
    let d = env_dir("LOCALAPPDATA").join("WatchBridge");
    let _ = fs::create_dir_all(&d);
    d
}

pub fn log_path() -> PathBuf {
    log_dir().join("watchbridge.log")
}

/// 访问 token：环境变量 WATCHBRIDGE_TOKEN → 文件 → 随机生成 16 位
pub fn load_or_create_token() -> String {
    if let Ok(t) = std::env::var("WATCHBRIDGE_TOKEN") {
        if !t.is_empty() {
            return t;
        }
    }
    let file = config_dir().join("token");
    if let Ok(s) = fs::read_to_string(&file) {
        let t = s.trim().to_string();
        if !t.is_empty() {
            return t;
        }
    }
    const CHARS: &[u8] = b"abcdefghijkmnpqrstuvwxyz23456789";
    let mut buf = [0u8; 16];
    getrandom::getrandom(&mut buf).expect("随机数");
    let token: String = buf.iter().map(|b| CHARS[*b as usize % CHARS.len()] as char).collect();
    let _ = fs::write(&file, &token);
    token
}

static LOG: OnceLock<Mutex<Option<fs::File>>> = OnceLock::new();

/// 写一行日志：[时:分:秒] 内容
pub fn log(msg: impl AsRef<str>) {
    let mut t = unsafe { std::mem::zeroed() };
    unsafe { GetLocalTime(&mut t) };
    let t: windows_sys::Win32::Foundation::SYSTEMTIME = t;
    let line = format!("[{:02}:{:02}:{:02}] {}\r\n", t.wHour, t.wMinute, t.wSecond, msg.as_ref());
    let m = LOG.get_or_init(|| {
        Mutex::new(OpenOptions::new().create(true).append(true).open(log_path()).ok())
    });
    if let Ok(mut f) = m.lock() {
        if let Some(f) = f.as_mut() {
            let _ = f.write_all(line.as_bytes());
        }
    }
}

fn is_excluded_ip(ip: Ipv4Addr) -> bool {
    let [a, b, _, _] = ip.octets();
    ip.is_loopback()
        || ip.is_link_local()
        || ip.is_unspecified()
        || ip.is_multicast()
        || ip.is_broadcast()
        // RFC 2544 基准测试网段：Clash / Mihomo / sing-box 等代理 TUN 模式常用 198.18.0.0/15
        || (a == 198 && (b == 18 || b == 19))
}

fn ip_range_rank(ip: Ipv4Addr) -> u8 {
    let [a, b, _, _] = ip.octets();
    if a == 192 && b == 168 {
        0 // 常见家用 / 办公局域网
    } else if a == 10 {
        1
    } else if a == 172 && (16..=31).contains(&b) {
        2
    } else if a == 100 && (64..=127).contains(&b) {
        4 // CGNAT / Tailscale 等虚拟组网，优先级低于物理局域网
    } else {
        3
    }
}

fn is_virtual_adapter(desc: &str, name: &str, if_type: u32) -> bool {
    if if_type == IF_TYPE_TUNNEL || if_type == IF_TYPE_PROP_VIRTUAL {
        return true;
    }
    let d = desc.to_ascii_lowercase();
    let n = name.to_ascii_lowercase();
    if matches!(n.as_str(), "meta" | "tun" | "utun" | "mihomo" | "clash" | "singbox" | "sing-box") {
        return true;
    }
    const KEYWORDS: &[&str] = &[
        "wintun",
        "wireguard",
        "tailscale",
        "zerotier",
        "clash",
        "mihomo",
        "sing-box",
        "meta tunnel",
        "tunnel",
        "openvpn",
        "tap-windows",
        "tap-",
        "vpn",
        "vethernet",
        "hyper-v",
        "vmware",
        "virtualbox",
        "vbox",
        "virtual",
        "wsl",
        "bluetooth",
        "loopback",
        "npcap",
        "teredo",
        "isatap",
        "oraybox",
        "hamachi",
        "radmin",
        "nekoray",
        "v2ray",
    ];
    KEYWORDS.iter().any(|k| d.contains(k) || n.contains(k))
}

unsafe fn pwstr_to_string(ptr: *const u16) -> String {
    if ptr.is_null() {
        return String::new();
    }
    let mut len = 0usize;
    while len < 512 && *ptr.add(len) != 0 {
        len += 1;
    }
    String::from_utf16_lossy(std::slice::from_raw_parts(ptr, len))
}

/// 枚举本机所有可用的局域网 IPv4 地址，按优先级排序（物理有线/Wi-Fi + 有网关 + 常见私网优先，排除 Clash TUN 等虚拟网卡）
pub fn lan_ips() -> Vec<String> {
    let flags = GAA_FLAG_INCLUDE_GATEWAYS
        | GAA_FLAG_SKIP_ANYCAST
        | GAA_FLAG_SKIP_MULTICAST
        | GAA_FLAG_SKIP_DNS_SERVER;
    let mut size: u32 = 16 * 1024;
    let mut buf: Vec<u8> = vec![0; size as usize];

    for _ in 0..3 {
        let rc = unsafe {
            GetAdaptersAddresses(
                AF_INET as u32,
                flags,
                std::ptr::null_mut(),
                buf.as_mut_ptr() as *mut IP_ADAPTER_ADDRESSES_LH,
                &mut size,
            )
        };
        if rc == NO_ERROR {
            break;
        }
        if rc == ERROR_BUFFER_OVERFLOW {
            buf.resize(size as usize, 0);
            continue;
        }
        return Vec::new();
    }

    let mut candidates: Vec<((bool, bool, bool, u8, u32), Ipv4Addr)> = Vec::new();
    let mut cur = buf.as_ptr() as *const IP_ADAPTER_ADDRESSES_LH;
    while !cur.is_null() {
        let a = unsafe { &*cur };
        if a.OperStatus == IfOperStatusUp && a.IfType != IF_TYPE_SOFTWARE_LOOPBACK {
            let desc = unsafe { pwstr_to_string(a.Description) };
            let name = unsafe { pwstr_to_string(a.FriendlyName) };
            let virtual_nic = is_virtual_adapter(&desc, &name, a.IfType);
            let not_lan_type = a.IfType != IF_TYPE_ETHERNET_CSMACD && a.IfType != IF_TYPE_IEEE80211;
            let no_gateway = a.FirstGatewayAddress.is_null();
            let metric = a.Ipv4Metric;

            let mut ua = a.FirstUnicastAddress;
            while !ua.is_null() {
                let u = unsafe { &*ua };
                if !u.Address.lpSockaddr.is_null() {
                    let sa = unsafe { &*u.Address.lpSockaddr };
                    if sa.sa_family == AF_INET {
                        let sin = unsafe { &*(u.Address.lpSockaddr as *const SOCKADDR_IN) };
                        let b = unsafe { sin.sin_addr.S_un.S_un_b };
                        let ip = Ipv4Addr::new(b.s_b1, b.s_b2, b.s_b3, b.s_b4);
                        if !is_excluded_ip(ip) {
                            let key = (virtual_nic, not_lan_type, no_gateway, ip_range_rank(ip), metric);
                            candidates.push((key, ip));
                        }
                    }
                }
                ua = u.Next;
            }
        }
        cur = a.Next;
    }

    candidates.sort_by_key(|(k, _)| *k);

    // 只要存在非虚拟物理网卡地址，就只返回物理网卡地址（避免把 VPN 虚拟 IP 混进优先列表）
    let has_physical = candidates.iter().any(|((v, ..), _)| !*v);
    let mut result = Vec::new();
    for ((virtual_nic, ..), ip) in candidates {
        if has_physical && virtual_nic {
            continue;
        }
        let s = ip.to_string();
        if !result.contains(&s) {
            result.push(s);
        }
    }
    result
}

/// 局域网 IP：优先从物理网卡选真实局域网地址，避开 Clash TUN（198.18.0.1）等虚拟网卡
pub fn primary_ip() -> String {
    if let Some(ip) = lan_ips().into_iter().next() {
        return ip;
    }
    // 兜底：UDP「连接」外网看系统默认出口（排除 198.18.0.0/15 等虚拟地址）
    if let Ok(addr) = UdpSocket::bind("0.0.0.0:0").and_then(|s| {
        s.connect("8.8.8.8:80")?;
        s.local_addr()
    }) {
        if let IpAddr::V4(ip) = addr.ip() {
            if !is_excluded_ip(ip) {
                return ip.to_string();
            }
        }
    }
    "127.0.0.1".into()
}

/// UTF-16 字符串（Win32 API 用），带结尾 0
pub fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn filters_clash_tun_and_virtual_adapters() {
        assert!(is_excluded_ip(Ipv4Addr::new(198, 18, 0, 1)));
        assert!(is_excluded_ip(Ipv4Addr::new(198, 19, 255, 1)));
        assert!(is_excluded_ip(Ipv4Addr::new(169, 254, 4, 185)));
        assert!(is_excluded_ip(Ipv4Addr::new(127, 0, 0, 1)));
        assert!(!is_excluded_ip(Ipv4Addr::new(192, 168, 1, 37)));
        assert!(!is_excluded_ip(Ipv4Addr::new(10, 0, 0, 5)));

        assert!(is_virtual_adapter("Meta Tunnel", "Meta", IF_TYPE_PROP_VIRTUAL));
        assert!(is_virtual_adapter("TAP-Windows Adapter V9", "本地连接", IF_TYPE_ETHERNET_CSMACD));
        assert!(is_virtual_adapter("OrayBoxVPN Virtual Ethernet Adapter", "以太网 2", IF_TYPE_ETHERNET_CSMACD));
        assert!(!is_virtual_adapter("Intel(R) I211 Gigabit Network Connection", "以太网", IF_TYPE_ETHERNET_CSMACD));
        assert!(!is_virtual_adapter("Realtek 8822BE Wireless LAN 802.11ac PCI-E NIC", "WLAN", IF_TYPE_IEEE80211));
    }

    #[test]
    fn ranks_private_lan_ranges_correctly() {
        assert!(ip_range_rank(Ipv4Addr::new(192, 168, 1, 37)) < ip_range_rank(Ipv4Addr::new(10, 0, 0, 5)));
        assert!(ip_range_rank(Ipv4Addr::new(10, 0, 0, 5)) < ip_range_rank(Ipv4Addr::new(172, 16, 0, 10)));
        assert!(ip_range_rank(Ipv4Addr::new(172, 16, 0, 10)) < ip_range_rank(Ipv4Addr::new(100, 64, 0, 1)));
    }
}

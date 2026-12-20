use std::{
    collections::{BTreeMap, BTreeSet},
    error::Error,
    net::{IpAddr, Ipv4Addr, SocketAddr},
    time::{Duration, Instant},
};

use tokio::{net::TcpListener, task::JoinHandle};

use crate::{AppState, bonjour::BonjourAdvertisement, config::CacheServerOptions};

const RECONCILE_INTERVAL: Duration = Duration::from_secs(2);
const WARNING_INTERVAL: Duration = Duration::from_secs(30);

type ServerResult = Result<(), Box<dyn Error + Send + Sync>>;

struct PairedListenerTask {
    task: JoinHandle<ServerResult>,
}

impl PairedListenerTask {
    async fn stop(mut self) {
        self.task.abort();
        let _ = (&mut self.task).await;
    }
}

impl Drop for PairedListenerTask {
    fn drop(&mut self) {
        self.task.abort();
    }
}

#[derive(Default)]
struct WarningLimiter {
    last_warning: Option<Instant>,
}

impl WarningLimiter {
    fn warn(&mut self, message: impl std::fmt::Display) {
        let now = Instant::now();
        if self
            .last_warning
            .is_none_or(|last| now.duration_since(last) >= WARNING_INTERVAL)
        {
            eprintln!("warning: LAN listener reconciliation: {message}");
            self.last_warning = Some(now);
        }
    }
}

pub(crate) async fn run(
    interface_name: String,
    grpc_port: u16,
    media_port: u16,
    state: AppState,
) -> ServerResult {
    let mut active = BTreeMap::<Ipv4Addr, PairedListenerTask>::new();
    let mut advertisement = None;
    let mut warnings = WarningLimiter::default();
    let mut interval = tokio::time::interval(RECONCILE_INTERVAL);
    interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);

    loop {
        interval.tick().await;
        active.retain(|_, pair| !pair.task.is_finished());

        let desired = match interface_ipv4_addresses(&interface_name) {
            Ok(addresses) => addresses,
            Err(error) => {
                warnings.warn(format_args!("cannot enumerate interfaces: {error}"));
                update_advertisement(
                    &mut advertisement,
                    &state.options,
                    &BTreeSet::new(),
                    &mut warnings,
                );
                continue;
            }
        };

        let before = active.keys().copied().collect::<BTreeSet<_>>();
        let mut failed = BTreeSet::new();
        for address in desired.difference(&before).copied().collect::<Vec<_>>() {
            match bind_pair(address, grpc_port, media_port).await {
                Ok((grpc_listener, media_listener)) => {
                    let pair_state = state.clone();
                    let task = tokio::spawn(async move {
                        tokio::select! {
                            result = crate::run_grpc_listener(grpc_listener, pair_state.clone()) => result,
                            result = crate::run_media_listener(media_listener, pair_state) => result,
                        }
                    });
                    active.insert(address, PairedListenerTask { task });
                }
                Err(error) => {
                    failed.insert(address);
                    warnings.warn(format_args!(
                        "could not bind paired address {address}: {error}"
                    ));
                }
            }
        }

        let next = next_active_addresses(&before, &desired, &failed);
        let stale = active
            .keys()
            .filter(|address| !next.contains(address))
            .copied()
            .collect::<Vec<_>>();
        for address in stale {
            if let Some(pair) = active.remove(&address) {
                pair.stop().await;
            }
        }

        let live = active
            .keys()
            .filter(|address| desired.contains(address))
            .copied()
            .collect::<BTreeSet<_>>();
        update_advertisement(&mut advertisement, &state.options, &live, &mut warnings);
    }
}

fn interface_ipv4_addresses(interface_name: &str) -> std::io::Result<BTreeSet<Ipv4Addr>> {
    let interfaces = if_addrs::get_if_addrs()?;
    let addresses = interfaces
        .into_iter()
        .filter_map(|interface| match interface.addr {
            if_addrs::IfAddr::V4(address) => Some((interface.name, IpAddr::V4(address.ip))),
            if_addrs::IfAddr::V6(_) => None,
        });
    Ok(private_ipv4_addresses(interface_name, addresses))
}

fn private_ipv4_addresses(
    interface_name: &str,
    addresses: impl IntoIterator<Item = (String, IpAddr)>,
) -> BTreeSet<Ipv4Addr> {
    addresses
        .into_iter()
        .filter_map(|(name, address)| {
            if name != interface_name {
                return None;
            }
            let IpAddr::V4(address) = address else {
                return None;
            };
            address.is_private().then_some(address)
        })
        .collect()
}

fn next_active_addresses(
    active: &BTreeSet<Ipv4Addr>,
    desired: &BTreeSet<Ipv4Addr>,
    failed_bindings: &BTreeSet<Ipv4Addr>,
) -> BTreeSet<Ipv4Addr> {
    if desired.is_empty() {
        return BTreeSet::new();
    }

    let missing = desired.difference(active).copied().collect::<BTreeSet<_>>();
    let successful_new = missing
        .difference(failed_bindings)
        .copied()
        .collect::<BTreeSet<_>>();
    if missing.is_empty() || !successful_new.is_empty() {
        return active
            .intersection(desired)
            .copied()
            .chain(successful_new)
            .collect();
    }

    active.clone()
}

async fn bind_pair(
    address: Ipv4Addr,
    grpc_port: u16,
    media_port: u16,
) -> std::io::Result<(TcpListener, TcpListener)> {
    let grpc_listener =
        crate::bind_tcp_listener(SocketAddr::new(IpAddr::V4(address), grpc_port)).await?;
    let media_listener =
        crate::bind_tcp_listener(SocketAddr::new(IpAddr::V4(address), media_port)).await?;
    Ok((grpc_listener, media_listener))
}

fn update_advertisement(
    advertisement: &mut Option<BonjourAdvertisement>,
    options: &CacheServerOptions,
    addresses: &BTreeSet<Ipv4Addr>,
    warnings: &mut WarningLimiter,
) {
    if !options.bonjour_enabled {
        advertisement.take();
        return;
    }

    let result = if let Some(advertisement) = advertisement.as_mut() {
        advertisement.update_lan_addresses(options, addresses)
    } else {
        match BonjourAdvertisement::start_lan(options, addresses) {
            Ok(next) => {
                *advertisement = next;
                return;
            }
            Err(error) => Err(error),
        }
    };

    if let Err(error) = result {
        advertisement.take();
        warnings.warn(format_args!("Bonjour update failed: {error}"));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn selected_interface_keeps_only_rfc1918_ipv4_addresses() {
        let selected = private_ipv4_addresses(
            "en7",
            [
                ("en7".to_owned(), IpAddr::V4(Ipv4Addr::new(10, 0, 1, 2))),
                ("en7".to_owned(), IpAddr::V4(Ipv4Addr::new(172, 16, 1, 2))),
                ("en7".to_owned(), IpAddr::V4(Ipv4Addr::new(192, 168, 1, 2))),
                ("en7".to_owned(), IpAddr::V4(Ipv4Addr::new(8, 8, 8, 8))),
                ("en7".to_owned(), IpAddr::V4(Ipv4Addr::LOCALHOST)),
                ("en0".to_owned(), IpAddr::V4(Ipv4Addr::new(192, 168, 1, 3))),
                ("en7".to_owned(), "fd00::1".parse().unwrap()),
            ],
        );

        assert_eq!(
            BTreeSet::from([
                Ipv4Addr::new(10, 0, 1, 2),
                Ipv4Addr::new(172, 16, 1, 2),
                Ipv4Addr::new(192, 168, 1, 2),
            ]),
            selected
        );
    }

    #[test]
    fn reconciliation_replaces_stale_pair_after_successful_bind() {
        let address_a = Ipv4Addr::new(192, 168, 1, 10);
        let address_b = Ipv4Addr::new(192, 168, 1, 11);
        assert_eq!(
            BTreeSet::from([address_b]),
            next_active_addresses(
                &BTreeSet::from([address_a]),
                &BTreeSet::from([address_b]),
                &BTreeSet::new(),
            )
        );
    }

    #[test]
    fn reconciliation_removes_pairs_when_interface_has_no_private_address() {
        let address = Ipv4Addr::new(192, 168, 1, 10);
        assert!(
            next_active_addresses(
                &BTreeSet::from([address]),
                &BTreeSet::new(),
                &BTreeSet::new()
            )
            .is_empty()
        );
    }

    #[test]
    fn unchanged_address_set_does_not_churn_pairs() {
        let addresses = BTreeSet::from([Ipv4Addr::new(192, 168, 1, 10)]);
        assert_eq!(
            addresses,
            next_active_addresses(&addresses, &addresses, &BTreeSet::new())
        );
    }

    #[test]
    fn failed_new_pair_preserves_previously_active_pairs() {
        let address_a = Ipv4Addr::new(192, 168, 1, 10);
        let address_b = Ipv4Addr::new(192, 168, 1, 11);
        assert_eq!(
            BTreeSet::from([address_a]),
            next_active_addresses(
                &BTreeSet::from([address_a]),
                &BTreeSet::from([address_b]),
                &BTreeSet::from([address_b]),
            )
        );
    }

    #[cfg(target_os = "macos")]
    #[tokio::test]
    async fn paired_loopback_listeners_serve_grpc_health_and_http_ranges() {
        use crate::generated::tvos_net_player::v1::{
            CheckHealthRequest, GetPlaybackSourceRequest, ListLibraryItemsRequest,
            library_service_client::LibraryServiceClient,
            server_service_client::ServerServiceClient,
        };
        use reqwest::StatusCode;

        let root = tempfile::tempdir().expect("temporary root should be created");
        let root_path = root
            .path()
            .canonicalize()
            .expect("root should canonicalize");
        let movie_dir = root_path.join("Movies");
        std::fs::create_dir_all(&movie_dir).expect("movie directory should be created");
        std::fs::write(movie_dir.join("Sample Clip.mp4"), b"0123456789abcdef")
            .expect("fixture media should be written");

        let grpc_reservation = std::net::TcpListener::bind((Ipv4Addr::LOCALHOST, 0))
            .expect("gRPC port should be allocated");
        let media_reservation = std::net::TcpListener::bind((Ipv4Addr::LOCALHOST, 0))
            .expect("media port should be allocated");
        let grpc_port = grpc_reservation
            .local_addr()
            .expect("gRPC address should be available")
            .port();
        let media_port = media_reservation
            .local_addr()
            .expect("media address should be available")
            .port();
        drop((grpc_reservation, media_reservation));
        let grpc_url = format!("http://127.0.0.1:{grpc_port}");
        let media_url = format!("http://127.0.0.1:{media_port}");
        let state = AppState::new(CacheServerOptions {
            server_name: "Paired Listener Test".to_owned(),
            root_path: root_path.clone(),
            task_state_path: root_path.join(".state").join("tasks.json"),
            grpc_listen_url: grpc_url.clone(),
            media_listen_url: media_url,
            bilibili_worker_enabled: false,
            ..CacheServerOptions::default()
        });
        let (grpc_listener, media_listener) = bind_pair(Ipv4Addr::LOCALHOST, grpc_port, media_port)
            .await
            .expect("paired loopback listeners should bind");
        let grpc_task = tokio::spawn(crate::run_grpc_listener(grpc_listener, state.clone()));
        let media_task = tokio::spawn(crate::run_media_listener(media_listener, state));

        let channel = tonic::transport::Endpoint::from_shared(grpc_url)
            .expect("gRPC URL should parse")
            .connect()
            .await
            .expect("gRPC listener should accept connections");
        let mut server = ServerServiceClient::new(channel.clone());
        let health = server
            .check_health(CheckHealthRequest {})
            .await
            .expect("health RPC should succeed")
            .into_inner();
        assert_eq!(
            crate::generated::tvos_net_player::v1::HealthState::Serving as i32,
            health.state
        );

        let mut library = LibraryServiceClient::new(channel);
        let items = library
            .list_library_items(ListLibraryItemsRequest::default())
            .await
            .expect("library listing should succeed")
            .into_inner();
        let item = items
            .items
            .iter()
            .find(|item| item.title == "Sample Clip")
            .expect("fixture media should be indexed");
        let playback = library
            .get_playback_source(GetPlaybackSourceRequest {
                item_id: item.id.clone(),
                variant_id: "original".to_owned(),
            })
            .await
            .expect("playback source should resolve")
            .into_inner();
        let range = reqwest::Client::new()
            .get(playback.uri)
            .header(reqwest::header::RANGE, "bytes=4-7")
            .send()
            .await
            .expect("HTTP range request should succeed");
        assert_eq!(StatusCode::PARTIAL_CONTENT, range.status());
        assert_eq!("bytes 4-7/16", range.headers()["content-range"]);
        assert_eq!("4567", range.text().await.expect("range body should read"));

        grpc_task.abort();
        media_task.abort();
        let _ = grpc_task.await;
        let _ = media_task.await;
    }
}

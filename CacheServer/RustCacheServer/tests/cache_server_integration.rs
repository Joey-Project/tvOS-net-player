use std::{
    collections::HashSet,
    net::TcpListener,
    path::{Path, PathBuf},
    time::Duration,
};

use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
#[cfg(unix)]
use reqwest::StatusCode;
use tempfile::TempDir;
use tokio::task::JoinHandle;
use tonic::{Code, Request};
use tvos_net_player_cache_server::{
    AppState,
    config::CacheServerOptions,
    generated::tvos_net_player::v1::{
        CancelTaskRequest, CheckHealthRequest, CreateBilibiliTaskRequest, DeleteLibraryItemRequest,
        GetHlsCacheStatusRequest, GetLibraryItemRequest, GetMediaDirectorySettingsRequest,
        GetPlaybackSourceRequest, GetServerInfoRequest, GetTaskRequest, LibraryFilter,
        LibrarySource, ListCacheRootsRequest, ListLibraryItemsRequest,
        ListLocalMediaEntriesRequest, RescanLibraryRequest, ServerCapability, TaskState,
        UpdateMediaDirectorySettingsRequest, WatchTasksRequest,
        cache_service_client::CacheServiceClient, library_service_client::LibraryServiceClient,
        server_service_client::ServerServiceClient, task_service_client::TaskServiceClient,
    },
    run_grpc_server, run_media_server,
};

#[cfg(unix)]
use tvos_net_player_cache_server::generated::tvos_net_player::v1::PlaybackProtocol;

#[tokio::test]
async fn serves_library_control_plane_and_http_range_media() {
    let server = TestServer::start().await;
    let channel = server.channel().await;

    let mut server_client = ServerServiceClient::new(channel.clone());
    let info = server_client
        .get_server_info(GetServerInfoRequest {})
        .await
        .unwrap()
        .into_inner();
    assert_eq!("Test Cache", info.name);
    assert!(
        info.capabilities
            .contains(&(ServerCapability::BilibiliTasks as i32))
    );
    assert!(
        info.capabilities
            .contains(&(ServerCapability::BilibiliResolve as i32))
    );
    assert!(
        info.capabilities
            .contains(&(ServerCapability::BilibiliTaskSelection as i32))
    );
    assert!(info.capabilities.contains(&(ServerCapability::Hls as i32)));
    assert!(
        info.capabilities
            .contains(&(ServerCapability::LibraryItemDelete as i32))
    );
    #[cfg(unix)]
    assert!(
        info.capabilities
            .contains(&(ServerCapability::HttpRange as i32))
    );
    #[cfg(not(unix))]
    assert!(
        !info
            .capabilities
            .contains(&(ServerCapability::HttpRange as i32))
    );

    let health = server_client
        .check_health(CheckHealthRequest {})
        .await
        .unwrap()
        .into_inner();
    assert_eq!(
        tvos_net_player_cache_server::generated::tvos_net_player::v1::HealthState::Serving as i32,
        health.state
    );

    let mut library_client = LibraryServiceClient::new(channel.clone());
    let library = library_client
        .list_library_items(ListLibraryItemsRequest::default())
        .await
        .unwrap()
        .into_inner();
    assert_eq!(1, library.items.len());
    let item = &library.items[0];
    assert_eq!("Sample Clip", item.title);
    assert_eq!("Movies/Sample Clip.mp4", item.subtitle);
    assert_eq!(LibrarySource::LocalCache as i32, item.source);

    #[cfg(unix)]
    {
        assert_eq!(1, item.variants.len());
        assert_eq!(PlaybackProtocol::HttpFile as i32, item.variants[0].protocol);

        let playback = library_client
            .get_playback_source(GetPlaybackSourceRequest {
                item_id: item.id.clone(),
                variant_id: "original".to_owned(),
            })
            .await
            .unwrap()
            .into_inner();
        assert_eq!(PlaybackProtocol::HttpFile as i32, playback.protocol);

        let http = reqwest::Client::new();
        let range_response = http
            .get(&playback.uri)
            .header(reqwest::header::RANGE, "bytes=4-7")
            .send()
            .await
            .unwrap();
        assert_eq!(StatusCode::PARTIAL_CONTENT, range_response.status());
        assert_eq!("bytes", range_response.headers()["accept-ranges"]);
        assert_eq!("bytes 4-7/16", range_response.headers()["content-range"]);
        assert_eq!("4567", range_response.text().await.unwrap());

        let head_response = http.head(&playback.uri).send().await.unwrap();
        assert_eq!(StatusCode::OK, head_response.status());
        assert_eq!("16", head_response.headers()["content-length"]);
        assert_eq!(0, head_response.bytes().await.unwrap().len());

        let wrong_port_response = http
            .get(format!(
                "{}/media/{}/original",
                server.grpc_url,
                urlencoding::encode(&item.id)
            ))
            .send()
            .await;
        assert!(
            wrong_port_response
                .map(|response| !response.status().is_success())
                .unwrap_or(true),
            "media must not be served from the gRPC listener"
        );
    }

    #[cfg(not(unix))]
    {
        assert!(item.variants.is_empty());
        let error = library_client
            .get_playback_source(GetPlaybackSourceRequest {
                item_id: item.id.clone(),
                variant_id: "original".to_owned(),
            })
            .await
            .unwrap_err();
        assert_eq!(Code::FailedPrecondition, error.code());
    }
}

#[tokio::test]
async fn rejects_path_escape_and_symlink_media() {
    let server = TestServer::start().await;
    let channel = server.channel().await;
    let mut library_client = LibraryServiceClient::new(channel);

    let traversal_id = item_id("../outside.mp4");
    let traversal_error = library_client
        .get_library_item(GetLibraryItemRequest { id: traversal_id })
        .await
        .unwrap_err();
    assert_eq!(Code::NotFound, traversal_error.code());

    let linked_id = item_id("Movies/Linked Outside.mp4");
    let linked_error = library_client
        .get_playback_source(GetPlaybackSourceRequest {
            item_id: linked_id,
            variant_id: "original".to_owned(),
        })
        .await
        .unwrap_err();
    #[cfg(unix)]
    assert_eq!(Code::NotFound, linked_error.code());
    #[cfg(not(unix))]
    assert_eq!(Code::FailedPrecondition, linked_error.code());
}

#[tokio::test]
async fn discovers_multiple_read_only_media_roots_without_granting_mutation() {
    let fixture = tempfile::tempdir().unwrap();
    let first = fixture.path().join("First");
    let second = fixture.path().join("Second");
    let initially_missing = fixture.path().join("Missing");
    let outside = fixture.path().join("Outside.mp4");
    std::fs::write(&outside, b"outside").unwrap();
    for root in [&first, &second] {
        let movies = root.join("Movies");
        std::fs::create_dir_all(&movies).unwrap();
        std::fs::write(movies.join("Shared Clip.mp4"), b"readonly-media-bytes").unwrap();
        std::fs::write(movies.join("Notes.txt"), b"plain text").unwrap();
        create_symlink(&outside, &movies.join("Linked Outside.mp4"));
    }
    let first = first.canonicalize().unwrap();
    let second = second.canonicalize().unwrap();
    let server = TestServer::start_with_options(
        "127.0.0.1",
        vec![first.clone(), second, initially_missing.clone()],
    )
    .await;
    let channel = server.channel().await;
    let mut library_client = LibraryServiceClient::new(channel.clone());
    let mut cache_client = CacheServiceClient::new(channel.clone());

    let disabled_update = cache_client
        .update_media_directory_settings(UpdateMediaDirectorySettingsRequest {
            expected_revision: 0,
            directories: vec![first.to_string_lossy().into_owned()],
        })
        .await
        .unwrap_err();
    assert_eq!(Code::Unavailable, disabled_update.code());

    let roots = cache_client
        .list_cache_roots(ListCacheRootsRequest {})
        .await
        .unwrap()
        .into_inner()
        .roots;
    assert_eq!(4, roots.len());
    assert!(
        roots
            .iter()
            .any(|root| root.id == "default" && root.writable)
    );
    assert_eq!(3, roots.iter().filter(|root| !root.writable).count());
    let primary_root = roots
        .iter()
        .find(|root| root.id == "default")
        .expect("primary cache root should be listed");
    assert!(primary_root.local_media_label.is_empty());
    let first_import = roots
        .iter()
        .find(|root| root.local_media_label == "First")
        .expect("static read-only roots should expose a safe basename");
    assert_eq!("Read-only Media 1", first_import.label);
    assert!(
        first_import.path.is_empty(),
        "imported root paths stay redacted"
    );

    #[cfg(unix)]
    {
        let mut server_client = ServerServiceClient::new(channel.clone());
        let info = server_client
            .get_server_info(GetServerInfoRequest {})
            .await
            .unwrap()
            .into_inner();
        assert!(
            info.capabilities
                .contains(&(ServerCapability::LocalMediaBrowsing as i32))
        );

        let directories = library_client
            .list_local_media_entries(ListLocalMediaEntriesRequest {
                root_id: first_import.id.clone(),
                relative_directory: String::new(),
                after_name: String::new(),
                page_size: 20,
            })
            .await
            .unwrap()
            .into_inner();
        assert_eq!("Movies", directories.entries[0].name);
        assert!(directories.entries[0].item.is_none());
        let media = library_client
            .list_local_media_entries(ListLocalMediaEntriesRequest {
                root_id: first_import.id.clone(),
                relative_directory: "Movies".to_owned(),
                after_name: String::new(),
                page_size: 20,
            })
            .await
            .unwrap()
            .into_inner();
        assert_eq!(1, media.entries.len());
        assert_eq!("Shared Clip.mp4", media.entries[0].name);
        assert!(
            media.entries[0]
                .item
                .as_ref()
                .is_some_and(|item| item.read_only)
        );
    }
    let mut scoped_item_counts = Vec::new();
    for root in roots.iter().filter(|root| !root.writable) {
        let rescan = library_client
            .rescan_library(RescanLibraryRequest {
                cache_root_ids: vec![root.id.clone()],
            })
            .await
            .unwrap()
            .into_inner();
        scoped_item_counts.push(rescan.discovered_item_count);
    }
    scoped_item_counts.sort_unstable();
    assert_eq!(vec![0, 1, 1], scoped_item_counts);

    let first_page = library_client
        .list_library_items(ListLibraryItemsRequest {
            page_size: 1,
            ..Default::default()
        })
        .await
        .unwrap()
        .into_inner();
    assert_eq!(1, first_page.items.len());
    assert!(!first_page.next_page_token.is_empty());

    let mut items = first_page.items;
    let mut page_token = first_page.next_page_token;
    for _ in 0..2 {
        assert!(!page_token.is_empty());
        let page = library_client
            .list_library_items(ListLibraryItemsRequest {
                page_token,
                page_size: 1,
                ..Default::default()
            })
            .await
            .unwrap()
            .into_inner();
        items.extend(page.items);
        page_token = page.next_page_token;
    }
    assert!(page_token.is_empty());
    assert_eq!(
        3,
        items.len(),
        "the unavailable extra root contributes no item"
    );
    assert_eq!(
        3,
        items
            .iter()
            .map(|item| &item.id)
            .collect::<HashSet<_>>()
            .len()
    );
    assert_eq!(
        2,
        items
            .iter()
            .filter(|item| item.title == "Shared Clip")
            .count()
    );
    assert!(
        items
            .iter()
            .filter(|item| item.title == "Shared Clip")
            .all(|item| item.read_only)
    );
    assert!(items.iter().all(|item| item.title != "Notes"));
    assert!(
        items
            .iter()
            .any(|item| item.title == "Sample Clip" && !item.read_only)
    );

    let filtered = library_client
        .list_library_items(ListLibraryItemsRequest {
            filter: Some(LibraryFilter {
                search_text: "Shared Clip".to_owned(),
                ..Default::default()
            }),
            ..Default::default()
        })
        .await
        .unwrap()
        .into_inner();
    assert_eq!(2, filtered.items.len());

    let writable_only = library_client
        .list_library_items(ListLibraryItemsRequest {
            page_size: 1,
            filter: Some(LibraryFilter {
                exclude_read_only: true,
                ..Default::default()
            }),
            ..Default::default()
        })
        .await
        .unwrap()
        .into_inner();
    assert_eq!(1, writable_only.items.len());
    assert_eq!("Sample Clip", writable_only.items[0].title);
    assert!(writable_only.next_page_token.is_empty());

    for item in items.iter().filter(|item| item.read_only) {
        let error = cache_client
            .delete_library_item(DeleteLibraryItemRequest {
                id: item.id.clone(),
            })
            .await
            .unwrap_err();
        assert_eq!(Code::PermissionDenied, error.code());
    }

    std::fs::create_dir(&initially_missing).unwrap();
    std::fs::write(initially_missing.join("Reconnected.mp4"), b"reconnected").unwrap();
    let refreshed = library_client
        .list_library_items(ListLibraryItemsRequest::default())
        .await
        .unwrap()
        .into_inner();
    assert_eq!(4, refreshed.items.len());
    assert!(
        refreshed
            .items
            .iter()
            .any(|item| item.read_only && item.title == "Reconnected")
    );

    #[cfg(unix)]
    {
        let item = items
            .iter()
            .find(|item| item.title == "Shared Clip")
            .unwrap();
        let playback = library_client
            .get_playback_source(GetPlaybackSourceRequest {
                item_id: item.id.clone(),
                variant_id: "original".to_owned(),
            })
            .await
            .unwrap()
            .into_inner();
        let response = reqwest::Client::new()
            .get(&playback.uri)
            .header(reqwest::header::RANGE, "bytes=0-3")
            .send()
            .await
            .unwrap();
        assert_eq!(StatusCode::PARTIAL_CONTENT, response.status());
        assert_eq!(b"read", response.bytes().await.unwrap().as_ref());
    }
}

#[cfg(unix)]
#[tokio::test]
async fn browses_read_only_local_media_and_uses_normal_playback_mapping() {
    let fixture = tempfile::tempdir().unwrap();
    let allowed_base = fixture.path().join("allowed");
    let root = allowed_base.join("Imported");
    let outside = fixture.path().join("outside");
    std::fs::create_dir_all(root.join("01 Nested/Deep")).unwrap();
    std::fs::create_dir(root.join("00 Empty")).unwrap();
    std::fs::create_dir(&outside).unwrap();
    std::fs::write(root.join("02 Clip.mp4"), b"imported-media-bytes").unwrap();
    std::fs::write(root.join("03 Notes.txt"), b"not media").unwrap();
    std::fs::write(root.join("04 Track.mp3"), b"audio-media-bytes").unwrap();
    std::fs::write(outside.join("outside.mp4"), b"outside").unwrap();
    create_symlink(&outside, &root.join("05 Linked Directory"));
    create_symlink(&outside.join("outside.mp4"), &root.join("06 Linked.mp4"));
    let allowed_base = allowed_base.canonicalize().unwrap();
    let root = root.canonicalize().unwrap();
    let server =
        TestServer::start_with_all_options("127.0.0.1", vec![root.clone()], vec![allowed_base])
            .await;
    let channel = server.channel().await;
    let mut server_client = ServerServiceClient::new(channel.clone());
    let info = server_client
        .get_server_info(GetServerInfoRequest {})
        .await
        .unwrap()
        .into_inner();
    assert!(
        info.capabilities
            .contains(&(ServerCapability::LocalMediaBrowsing as i32))
    );

    let mut cache_client = CacheServiceClient::new(channel.clone());
    let roots = cache_client
        .list_cache_roots(ListCacheRootsRequest {})
        .await
        .unwrap()
        .into_inner()
        .roots;
    let imported_root = roots
        .iter()
        .find(|root| !root.writable)
        .expect("configured imported root should be listed");
    assert_eq!("Imported", imported_root.local_media_label);
    assert_eq!("Read-only Media 1", imported_root.label);
    assert!(imported_root.path.is_empty());
    let root_id = imported_root.id.clone();

    let mut library_client = LibraryServiceClient::new(channel);
    let first = library_client
        .list_local_media_entries(ListLocalMediaEntriesRequest {
            root_id: root_id.clone(),
            relative_directory: String::new(),
            after_name: String::new(),
            page_size: 2,
        })
        .await
        .unwrap()
        .into_inner();
    assert_eq!(
        vec!["00 Empty", "01 Nested"],
        first
            .entries
            .iter()
            .map(|entry| entry.name.as_str())
            .collect::<Vec<_>>()
    );
    assert!(first.entries.iter().all(|entry| entry.item.is_none()));
    assert_eq!("01 Nested", first.next_after_name);

    let second = library_client
        .list_local_media_entries(ListLocalMediaEntriesRequest {
            root_id: root_id.clone(),
            relative_directory: String::new(),
            after_name: first.next_after_name,
            page_size: 2,
        })
        .await
        .unwrap()
        .into_inner();
    assert_eq!(
        vec!["02 Clip.mp4", "04 Track.mp3"],
        second
            .entries
            .iter()
            .map(|entry| entry.name.as_str())
            .collect::<Vec<_>>()
    );
    assert!(second.next_after_name.is_empty());
    assert!(second.entries.iter().all(|entry| {
        entry.item.as_ref().is_some_and(|item| item.read_only)
            && !entry.relative_path.starts_with('/')
    }));
    let clip = second
        .entries
        .iter()
        .find(|entry| entry.name == "02 Clip.mp4")
        .and_then(|entry| entry.item.as_ref())
        .expect("approved media entry should include a playable library item");
    assert!(clip.id.starts_with(&format!("local.{root_id}.")));

    let nested = library_client
        .list_local_media_entries(ListLocalMediaEntriesRequest {
            root_id: root_id.clone(),
            relative_directory: "01 Nested".to_owned(),
            after_name: String::new(),
            page_size: 20,
        })
        .await
        .unwrap()
        .into_inner();
    assert_eq!("Deep", nested.entries[0].name);
    let empty = library_client
        .list_local_media_entries(ListLocalMediaEntriesRequest {
            root_id: root_id.clone(),
            relative_directory: "01 Nested/Deep".to_owned(),
            after_name: String::new(),
            page_size: 20,
        })
        .await
        .unwrap()
        .into_inner();
    assert!(empty.entries.is_empty());

    for invalid_root in ["default", "unknown-root"] {
        let error = library_client
            .list_local_media_entries(ListLocalMediaEntriesRequest {
                root_id: invalid_root.to_owned(),
                relative_directory: String::new(),
                after_name: String::new(),
                page_size: 20,
            })
            .await
            .unwrap_err();
        assert_eq!(Code::InvalidArgument, error.code());
    }
    let traversal_error = library_client
        .list_local_media_entries(ListLocalMediaEntriesRequest {
            root_id: root_id.clone(),
            relative_directory: "../outside".to_owned(),
            after_name: String::new(),
            page_size: 20,
        })
        .await
        .unwrap_err();
    assert_eq!(Code::InvalidArgument, traversal_error.code());
    assert!(
        library_client
            .list_local_media_entries(ListLocalMediaEntriesRequest {
                root_id: root_id.clone(),
                relative_directory: "05 Linked Directory".to_owned(),
                after_name: String::new(),
                page_size: 20,
            })
            .await
            .is_err()
    );

    let playback = library_client
        .get_playback_source(GetPlaybackSourceRequest {
            item_id: clip.id.clone(),
            variant_id: "original".to_owned(),
        })
        .await
        .unwrap()
        .into_inner();
    let response = reqwest::get(playback.uri).await.unwrap();
    assert_eq!(reqwest::StatusCode::OK, response.status());
    assert_eq!(
        b"imported-media-bytes",
        response.bytes().await.unwrap().as_ref()
    );
}

#[tokio::test]
#[cfg(unix)]
async fn read_only_imports_use_media_allowlist_mime_and_explicit_narrowing() {
    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().join("Imports");
    std::fs::create_dir_all(&root).unwrap();
    std::fs::write(root.join("Film.MKV"), b"matroska-bytes").unwrap();
    std::fs::write(root.join("Transport.TS2"), b"transport-stream").unwrap();
    std::fs::write(root.join("Song.MP3"), b"mpeg-audio").unwrap();
    std::fs::write(root.join("Notes.txt"), b"not media").unwrap();
    let server =
        TestServer::start_with_options("127.0.0.1", vec![root.canonicalize().unwrap()]).await;
    let channel = server.channel().await;
    let mut library = LibraryServiceClient::new(channel);
    let listed = library
        .list_library_items(ListLibraryItemsRequest::default())
        .await
        .unwrap()
        .into_inner();
    assert_eq!(4, listed.items.len());
    for (title, mime, bytes) in [
        ("Film", "video/x-matroska", "matroska-bytes"),
        ("Transport", "video/mp2t", "transport-stream"),
        ("Song", "audio/mpeg", "mpeg-audio"),
    ] {
        let item = listed
            .items
            .iter()
            .find(|item| item.title == title)
            .unwrap();
        let playback = library
            .get_playback_source(GetPlaybackSourceRequest {
                item_id: item.id.clone(),
                variant_id: "original".to_owned(),
            })
            .await
            .unwrap()
            .into_inner();
        let response = reqwest::Client::new()
            .get(&playback.uri)
            .header(reqwest::header::RANGE, "bytes=0-2")
            .send()
            .await
            .unwrap();
        assert_eq!(StatusCode::PARTIAL_CONTENT, response.status());
        assert_eq!(mime, response.headers()[reqwest::header::CONTENT_TYPE]);
        assert_eq!(
            format!("bytes 0-2/{0}", bytes.len()),
            response.headers()[reqwest::header::CONTENT_RANGE]
        );
        assert_eq!(
            &bytes.as_bytes()[..3],
            response.bytes().await.unwrap().as_ref()
        );
    }

    let narrowed =
        TestServer::start_with_import_extension_override(root.clone(), vec!["mp3".to_owned()])
            .await;
    let page = LibraryServiceClient::new(narrowed.channel().await)
        .list_library_items(ListLibraryItemsRequest::default())
        .await
        .unwrap()
        .into_inner();
    assert_eq!(
        vec!["Song"],
        page.items
            .iter()
            .map(|item| item.title.clone())
            .collect::<Vec<_>>()
    );
}

#[tokio::test]
async fn configures_lan_media_directories_with_revision_and_base_restrictions() {
    let area = tempfile::tempdir().unwrap();
    let base = area.path().join("Allowed");
    let child = base.join("Library");
    let outside = area.path().join("Outside");
    std::fs::create_dir_all(&child).unwrap();
    std::fs::create_dir_all(&outside).unwrap();
    std::fs::write(child.join("LAN Clip.mp4"), b"inside").unwrap();
    std::fs::write(outside.join("Outside Clip.mp4"), b"outside").unwrap();
    let base = base.canonicalize().unwrap();
    let child = child.canonicalize().unwrap();
    let outside = outside.canonicalize().unwrap();
    let server = TestServer::start_with_lan_browse_roots(vec![base.clone()]).await;
    let channel = server.channel().await;
    let mut cache_client = CacheServiceClient::new(channel.clone());
    let mut library_client = LibraryServiceClient::new(channel);

    let initial = cache_client
        .get_media_directory_settings(GetMediaDirectorySettingsRequest {})
        .await
        .unwrap()
        .into_inner();
    let server_info = ServerServiceClient::new(server.channel().await)
        .get_server_info(GetServerInfoRequest {})
        .await
        .unwrap()
        .into_inner();
    assert!(
        server_info
            .capabilities
            .contains(&(ServerCapability::MediaDirectorySettings as i32))
    );
    assert_eq!(
        vec![base.to_string_lossy().into_owned()],
        initial.allowed_base_directories
    );
    assert!(initial.directories.is_empty());
    let updated = cache_client
        .update_media_directory_settings(UpdateMediaDirectorySettingsRequest {
            expected_revision: initial.revision,
            directories: vec![child.to_string_lossy().into_owned()],
        })
        .await
        .unwrap()
        .into_inner();
    assert_eq!(
        vec![child.to_string_lossy().into_owned()],
        updated.directories
    );
    assert!(updated.revision > initial.revision);

    let outside_error = cache_client
        .update_media_directory_settings(UpdateMediaDirectorySettingsRequest {
            expected_revision: updated.revision,
            directories: vec![outside.to_string_lossy().into_owned()],
        })
        .await
        .unwrap_err();
    assert_eq!(Code::InvalidArgument, outside_error.code());
    let stale_error = cache_client
        .update_media_directory_settings(UpdateMediaDirectorySettingsRequest {
            expected_revision: initial.revision,
            directories: Vec::new(),
        })
        .await
        .unwrap_err();
    assert_eq!(Code::Aborted, stale_error.code());

    let current = cache_client
        .get_media_directory_settings(GetMediaDirectorySettingsRequest {})
        .await
        .unwrap()
        .into_inner();
    assert_eq!(updated.revision, current.revision);
    assert_eq!(updated.directories, current.directories);
    let listed = library_client
        .list_library_items(ListLibraryItemsRequest::default())
        .await
        .unwrap()
        .into_inner();
    let lan_item = listed
        .items
        .iter()
        .find(|item| item.title == "LAN Clip")
        .unwrap();
    assert!(lan_item.read_only);
    assert_eq!("Library/LAN Clip.mp4", lan_item.subtitle);

    let removed = cache_client
        .update_media_directory_settings(UpdateMediaDirectorySettingsRequest {
            expected_revision: current.revision,
            directories: Vec::new(),
        })
        .await
        .unwrap()
        .into_inner();
    assert!(removed.directories.is_empty());
    let after_remove = library_client
        .list_library_items(ListLibraryItemsRequest::default())
        .await
        .unwrap()
        .into_inner();
    assert!(
        after_remove
            .items
            .iter()
            .all(|item| item.title != "LAN Clip")
    );
}

#[cfg(unix)]
#[tokio::test]
async fn derives_playback_host_from_grpc_local_addr_for_wildcard_media_listener() {
    let server = TestServer::start_with_media_listen_host("0.0.0.0").await;
    let channel = server.channel().await;
    let mut library_client = LibraryServiceClient::new(channel);
    let library = library_client
        .list_library_items(ListLibraryItemsRequest::default())
        .await
        .unwrap()
        .into_inner();
    let item = &library.items[0];

    let playback = library_client
        .get_playback_source(GetPlaybackSourceRequest {
            item_id: item.id.clone(),
            variant_id: "original".to_owned(),
        })
        .await
        .unwrap()
        .into_inner();

    assert!(
        playback
            .uri
            .starts_with(&format!("{}/media/", server.media_url)),
        "playback uri should use the gRPC socket local address: {}",
        playback.uri
    );
}

#[tokio::test]
async fn returns_not_found_for_missing_hls_playback_session() {
    let server = TestServer::start().await;
    let http = reqwest::Client::new();

    let playlist_response = http
        .get(format!("{}/hls/session-1/master.m3u8", server.media_url))
        .send()
        .await
        .unwrap();
    assert_eq!(reqwest::StatusCode::NOT_FOUND, playlist_response.status());

    let segment_response = http
        .head(format!(
            "{}/hls/session-1/segments/segment-1.ts",
            server.media_url
        ))
        .send()
        .await
        .unwrap();
    assert_eq!(reqwest::StatusCode::NOT_FOUND, segment_response.status());
}

#[tokio::test]
async fn supports_cache_roots_rescan_and_bilibili_task_lifecycle() {
    let server = TestServer::start().await;
    let channel = server.channel().await;

    let mut cache_client = CacheServiceClient::new(channel.clone());
    let roots = cache_client
        .list_cache_roots(ListCacheRootsRequest {})
        .await
        .unwrap()
        .into_inner();
    assert_eq!(1, roots.roots.len());
    assert_eq!("default", roots.roots[0].id);
    assert!(roots.roots[0].writable);
    let hls_status = cache_client
        .get_hls_cache_status(GetHlsCacheStatusRequest {})
        .await
        .unwrap()
        .into_inner();
    assert!(hls_status.eviction_enabled);
    assert_eq!(50 * 1024 * 1024 * 1024, hls_status.max_bytes);
    assert_eq!(90, hls_status.high_watermark_percent);
    assert_eq!(80, hls_status.low_watermark_percent);
    assert_eq!(0, hls_status.used_bytes);
    assert_eq!(0, hls_status.completed_session_count);

    let mut library_client = LibraryServiceClient::new(channel.clone());
    let library = library_client
        .list_library_items(ListLibraryItemsRequest::default())
        .await
        .unwrap()
        .into_inner();
    assert_eq!(1, library.items.len());
    let deleted = cache_client
        .delete_library_item(DeleteLibraryItemRequest {
            id: library.items[0].id.clone(),
        })
        .await
        .unwrap()
        .into_inner();
    assert!(deleted.deleted);
    assert!(
        !server
            ._temp_root
            .path()
            .join("Movies")
            .join("Sample Clip.mp4")
            .exists()
    );
    let repeated_delete = cache_client
        .delete_library_item(DeleteLibraryItemRequest {
            id: library.items[0].id.clone(),
        })
        .await
        .unwrap()
        .into_inner();
    assert!(!repeated_delete.deleted);

    let rescan = library_client
        .rescan_library(RescanLibraryRequest {
            cache_root_ids: vec!["default".to_owned()],
        })
        .await
        .unwrap()
        .into_inner();
    assert_eq!(0, rescan.discovered_item_count);
    let missing_root = library_client
        .rescan_library(RescanLibraryRequest {
            cache_root_ids: vec!["missing".to_owned()],
        })
        .await
        .unwrap_err();
    assert_eq!(Code::NotFound, missing_root.code());

    let mut task_client = TaskServiceClient::new(channel.clone());
    let created = task_client
        .create_bilibili_task(CreateBilibiliTaskRequest {
            url_or_id: "  BV1task  ".to_owned(),
            options: None,
        })
        .await
        .unwrap()
        .into_inner();
    assert!(created.id.starts_with("bilibili-"));
    assert_eq!(TaskState::Queued as i32, created.state);
    assert_eq!("BV1task", created.source);

    let duplicate = task_client
        .create_bilibili_task(CreateBilibiliTaskRequest {
            url_or_id: "BV1task".to_owned(),
            options: None,
        })
        .await
        .unwrap()
        .into_inner();
    assert_eq!(created.id, duplicate.id);

    let mut watch_stream = task_client
        .watch_tasks(Request::new(WatchTasksRequest {
            ids: vec![created.id.clone()],
        }))
        .await
        .unwrap()
        .into_inner();
    let snapshot = tokio::time::timeout(Duration::from_secs(2), watch_stream.message())
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    assert_eq!(created.id, snapshot.task.unwrap().id);

    let cancelled = task_client
        .cancel_task(CancelTaskRequest {
            id: created.id.clone(),
        })
        .await
        .unwrap()
        .into_inner();
    assert_eq!(TaskState::Cancelled as i32, cancelled.state);

    let update = tokio::time::timeout(Duration::from_secs(2), watch_stream.message())
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    assert_eq!(TaskState::Cancelled as i32, update.task.unwrap().state);

    let cancelled_again = task_client
        .cancel_task(CancelTaskRequest {
            id: created.id.clone(),
        })
        .await
        .unwrap()
        .into_inner();
    assert_eq!(created.id, cancelled_again.id);

    let requeued = task_client
        .create_bilibili_task(CreateBilibiliTaskRequest {
            url_or_id: "BV1task".to_owned(),
            options: None,
        })
        .await
        .unwrap()
        .into_inner();
    assert_ne!(created.id, requeued.id);

    let empty_source = task_client
        .create_bilibili_task(CreateBilibiliTaskRequest {
            url_or_id: " ".to_owned(),
            options: None,
        })
        .await
        .unwrap_err();
    assert_eq!(Code::InvalidArgument, empty_source.code());

    let missing_task = task_client
        .get_task(GetTaskRequest {
            id: "missing".to_owned(),
        })
        .await
        .unwrap_err();
    assert_eq!(Code::NotFound, missing_task.code());
}

#[tokio::test]
async fn streams_complete_large_task_snapshot() {
    let server = TestServer::start().await;
    let channel = server.channel().await;
    let mut task_client = TaskServiceClient::new(channel);

    let mut expected_ids = Vec::new();
    for index in 0..130 {
        let task = task_client
            .create_bilibili_task(CreateBilibiliTaskRequest {
                url_or_id: format!("BVlarge{index}"),
                options: None,
            })
            .await
            .unwrap()
            .into_inner();
        expected_ids.push(task.id);
    }

    let mut stream = task_client
        .watch_tasks(WatchTasksRequest { ids: Vec::new() })
        .await
        .unwrap()
        .into_inner();
    let mut actual_ids = Vec::new();
    for _ in 0..expected_ids.len() {
        let event = tokio::time::timeout(Duration::from_secs(2), stream.message())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        actual_ids.push(event.task.unwrap().id);
    }

    expected_ids.sort();
    actual_ids.sort();
    assert_eq!(expected_ids, actual_ids);
}

struct TestServer {
    _temp_root: TempDir,
    _outside_root: TempDir,
    grpc_url: String,
    media_url: String,
    _grpc_task: JoinHandle<Result<(), Box<dyn std::error::Error + Send + Sync>>>,
    _media_task: JoinHandle<Result<(), Box<dyn std::error::Error + Send + Sync>>>,
}

impl TestServer {
    async fn start() -> Self {
        Self::start_with_media_listen_host("127.0.0.1").await
    }

    async fn start_with_media_listen_host(media_listen_host: &str) -> Self {
        Self::start_with_options(media_listen_host, Vec::new()).await
    }

    async fn start_with_options(
        media_listen_host: &str,
        read_only_media_dirs: Vec<PathBuf>,
    ) -> Self {
        Self::start_with_all_options(media_listen_host, read_only_media_dirs, Vec::new()).await
    }

    async fn start_with_lan_browse_roots(lan_media_browse_roots: Vec<PathBuf>) -> Self {
        Self::start_with_all_options("127.0.0.1", Vec::new(), lan_media_browse_roots).await
    }

    async fn start_with_all_options(
        media_listen_host: &str,
        read_only_media_dirs: Vec<PathBuf>,
        lan_media_browse_roots: Vec<PathBuf>,
    ) -> Self {
        Self::start_with_import_override(
            media_listen_host,
            read_only_media_dirs,
            lan_media_browse_roots,
            None,
        )
        .await
    }

    #[cfg(unix)]
    async fn start_with_import_extension_override(root: PathBuf, extensions: Vec<String>) -> Self {
        Self::start_with_import_override("127.0.0.1", vec![root], Vec::new(), Some(extensions))
            .await
    }

    async fn start_with_import_override(
        media_listen_host: &str,
        read_only_media_dirs: Vec<PathBuf>,
        lan_media_browse_roots: Vec<PathBuf>,
        import_allowed_extensions: Option<Vec<String>>,
    ) -> Self {
        let temp_root = tempfile::tempdir().unwrap();
        let root_path = temp_root.path().canonicalize().unwrap();
        let outside_root = tempfile::tempdir().unwrap();
        let movie_dir = root_path.join("Movies");
        std::fs::create_dir_all(&movie_dir).unwrap();
        std::fs::write(movie_dir.join("Sample Clip.mp4"), b"0123456789abcdef").unwrap();

        let outside = outside_root.path().join("Outside.mp4");
        std::fs::write(&outside, b"outside-cache-root").unwrap();
        create_symlink(&outside, &movie_dir.join("Linked Outside.mp4"));

        let grpc_port = free_port();
        let media_port = free_port();
        let grpc_url = format!("http://127.0.0.1:{grpc_port}");
        let media_listen_url = format!("http://{media_listen_host}:{media_port}");
        let media_url = format!("http://127.0.0.1:{media_port}");
        let mut allowed_extensions = CacheServerOptions::default().allowed_extensions;
        if let Some(extensions) = &import_allowed_extensions {
            allowed_extensions.clone_from(extensions);
        }
        if !read_only_media_dirs.is_empty() {
            allowed_extensions.push(".txt".to_owned());
        }
        let state = AppState::new(CacheServerOptions {
            server_name: "Test Cache".to_owned(),
            task_state_path: root_path.join(".state").join("tasks.json"),
            root_path,
            grpc_listen_url: grpc_url.clone(),
            media_listen_url,
            allow_library_item_delete: true,
            bilibili_worker_enabled: false,
            allowed_extensions,
            import_allowed_extensions,
            read_only_media_dirs,
            lan_media_browse_roots,
            ..CacheServerOptions::default()
        });

        let grpc_task = tokio::spawn(run_grpc_server(
            state.options.grpc_listen_addr().unwrap(),
            state.clone(),
        ));
        let media_task = tokio::spawn(run_media_server(
            state.options.media_listen_addr().unwrap(),
            state,
        ));

        wait_for_grpc(&grpc_url).await;
        Self {
            _temp_root: temp_root,
            _outside_root: outside_root,
            grpc_url,
            media_url,
            _grpc_task: grpc_task,
            _media_task: media_task,
        }
    }

    async fn channel(&self) -> tonic::transport::Channel {
        tonic::transport::Channel::from_shared(self.grpc_url.clone())
            .unwrap()
            .connect()
            .await
            .unwrap()
    }
}

fn free_port() -> u16 {
    TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port()
}

async fn wait_for_grpc(grpc_url: &str) {
    for _ in 0..50 {
        if tonic::transport::Channel::from_shared(grpc_url.to_owned())
            .unwrap()
            .connect()
            .await
            .is_ok()
        {
            return;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }

    panic!("gRPC server did not start");
}

fn item_id(relative_path: &str) -> String {
    format!(
        "local.default.{}",
        URL_SAFE_NO_PAD.encode(relative_path.as_bytes())
    )
}

fn create_symlink(source: &Path, link: &Path) {
    #[cfg(unix)]
    std::os::unix::fs::symlink(source, link).unwrap();

    #[cfg(windows)]
    std::os::windows::fs::symlink_file(source, link).unwrap();
}

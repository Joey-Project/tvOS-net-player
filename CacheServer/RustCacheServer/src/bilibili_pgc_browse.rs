use std::{sync::Arc, time::Duration};

use bbdown_core::{
    BiliClient, ClientConfig, Credentials, EndpointConfig, PGC_INDEX_MAX_PAGE_SIZE,
    PgcIndexFilterSelection, PgcIndexKind, PgcIndexOrder, PgcIndexPage, PgcIndexQuery,
    PgcTimetable, PgcTimetableKind, RestrictedAreaConfig,
};
use tokio::sync::Semaphore;

use crate::generated::tvos_net_player::v1::{
    BilibiliAnimeTimetable, BilibiliAnimeTimetableDay, BilibiliMovieFilterOption,
    BilibiliMovieFilters, BilibiliMovieOrder, BilibiliMoviePage, BilibiliPgcTitle,
    ListBilibiliMoviesRequest,
};

const MAX_MOVIE_PAGE: u32 = 1_000;
const MOVIE_PAGE_SIZE: u8 = 20;
const _: () = assert!(MOVIE_PAGE_SIZE <= PGC_INDEX_MAX_PAGE_SIZE);
const MAX_CONCURRENT_PGC_BROWSE_REQUESTS: usize = 2;
const PGC_BROWSE_REQUEST_TIMEOUT: Duration = Duration::from_secs(15);

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum PgcBrowseError {
    InvalidPage,
    InvalidMovieFilter,
    InvalidUpstreamPagination,
    InvalidUpstreamMovieIndex,
    UpstreamUnavailable,
}

#[derive(Clone)]
pub(crate) struct BilibiliPgcBrowse {
    client: BiliClient,
    permits: Arc<Semaphore>,
}

impl BilibiliPgcBrowse {
    pub(crate) fn new() -> Self {
        Self::with_client(BiliClient::new(anonymous_client_config(
            EndpointConfig::default(),
        )))
    }

    fn with_client(client: BiliClient) -> Self {
        Self {
            client,
            permits: Arc::new(Semaphore::new(MAX_CONCURRENT_PGC_BROWSE_REQUESTS)),
        }
    }

    pub(crate) async fn anime_timetable(&self) -> Result<BilibiliAnimeTimetable, PgcBrowseError> {
        let _permit = self
            .permits
            .acquire()
            .await
            .map_err(|_| PgcBrowseError::UpstreamUnavailable)?;
        let timetable = self
            .client
            .pgc_timetable(PgcTimetableKind::Anime)
            .await
            .map_err(|_| PgcBrowseError::UpstreamUnavailable)?;
        Ok(map_anime_timetable(timetable))
    }

    pub(crate) async fn movies(
        &self,
        request: ListBilibiliMoviesRequest,
    ) -> Result<BilibiliMoviePage, PgcBrowseError> {
        let requested_page = normalize_movie_page(request.page)?;
        let query = movie_query(request, requested_page)?;
        let _permit = self
            .permits
            .acquire()
            .await
            .map_err(|_| PgcBrowseError::UpstreamUnavailable)?;
        let index = self
            .client
            .pgc_index(query)
            .await
            .map_err(|error| match error {
                bbdown_core::Error::InvalidInput(_)
                | bbdown_core::Error::Json(_)
                | bbdown_core::Error::MissingField(_) => PgcBrowseError::InvalidUpstreamMovieIndex,
                _ => PgcBrowseError::UpstreamUnavailable,
            })?;
        let next_page = validate_next_page(requested_page, &index)?;
        Ok(BilibiliMoviePage {
            titles: index
                .items
                .into_iter()
                .map(|item| BilibiliPgcTitle {
                    season_id: item.season_id,
                    title: item.title,
                    subtitle: item.subtitle.unwrap_or_default(),
                    episode_id: 0,
                })
                .collect(),
            next_page,
        })
    }

    pub(crate) async fn movie_filters(&self) -> Result<BilibiliMovieFilters, PgcBrowseError> {
        let _permit = self
            .permits
            .acquire()
            .await
            .map_err(|_| PgcBrowseError::UpstreamUnavailable)?;
        let conditions = self
            .client
            .pgc_index_conditions(PgcIndexKind::Movie)
            .await
            .map_err(|_| PgcBrowseError::UpstreamUnavailable)?;
        let mut filters = BilibiliMovieFilters::default();
        for group in conditions.filters {
            let options = match group.field.as_str() {
                "area" => &mut filters.areas,
                "style_id" => &mut filters.genres,
                "release_date" => &mut filters.release_dates,
                _ => continue,
            };
            let mut seen = std::collections::HashSet::new();
            options.extend(group.values.into_iter().filter_map(|value| {
                if matches!(value.keyword.as_str(), "" | "-1")
                    || value.name.trim().is_empty()
                    || !seen.insert(value.keyword.clone())
                {
                    return None;
                }
                Some(BilibiliMovieFilterOption {
                    value: value.keyword,
                    label: value.name,
                })
            }));
        }
        Ok(filters)
    }
}

fn movie_query(
    request: ListBilibiliMoviesRequest,
    page: u32,
) -> Result<PgcIndexQuery, PgcBrowseError> {
    let order = match BilibiliMovieOrder::try_from(request.order) {
        Ok(BilibiliMovieOrder::Popular) => PgcIndexOrder::Play,
        Ok(BilibiliMovieOrder::RecentlyUpdated) => PgcIndexOrder::Updated,
        Ok(BilibiliMovieOrder::Score) => PgcIndexOrder::Score,
        Ok(BilibiliMovieOrder::ReleaseDate) => PgcIndexOrder::ReleaseDate,
        Err(_) => return Err(PgcBrowseError::InvalidMovieFilter),
    };
    let filter = |value: String| {
        if value.is_empty() {
            Ok(None)
        } else if value.len() > 256 || value.chars().any(char::is_control) {
            Err(PgcBrowseError::InvalidMovieFilter)
        } else {
            Ok(Some(value))
        }
    };
    Ok(PgcIndexQuery::new(PgcIndexKind::Movie)
        .with_page(page)
        .with_page_size(MOVIE_PAGE_SIZE)
        .with_order(order)
        .with_filters(PgcIndexFilterSelection {
            area: filter(request.area)?,
            style_id: filter(request.genre)?,
            release_date: filter(request.release_date)?,
            season_status: None,
        }))
}

fn anonymous_client_config(endpoints: EndpointConfig) -> ClientConfig {
    ClientConfig::default()
        .with_endpoints(endpoints)
        .with_credentials(Credentials::default())
        .with_access_key_provider(None)
        .with_restricted_area(RestrictedAreaConfig::default())
        .with_request_timeout(PGC_BROWSE_REQUEST_TIMEOUT)
}

fn map_anime_timetable(timetable: PgcTimetable) -> BilibiliAnimeTimetable {
    BilibiliAnimeTimetable {
        days: timetable
            .days
            .into_iter()
            .map(|day| BilibiliAnimeTimetableDay {
                date: day.date,
                date_ts: day.date_ts,
                is_today: day.is_today,
                titles: day
                    .episodes
                    .into_iter()
                    .map(|episode| BilibiliPgcTitle {
                        season_id: episode.season_id,
                        title: episode.title,
                        subtitle: publication_subtitle(&episode.pub_index, &episode.pub_time),
                        episode_id: if episode.published && !episode.delayed {
                            episode.episode_id.unwrap_or_default()
                        } else {
                            0
                        },
                    })
                    .collect(),
            })
            .collect(),
    }
}

fn publication_subtitle(pub_index: &str, pub_time: &str) -> String {
    match (pub_index.trim(), pub_time.trim()) {
        ("", "") => String::new(),
        ("", time) => time.to_owned(),
        (index, "") => index.to_owned(),
        (index, time) => format!("{index} | {time}"),
    }
}

fn normalize_movie_page(page: u32) -> Result<u32, PgcBrowseError> {
    let page = if page == 0 { 1 } else { page };
    if page > MAX_MOVIE_PAGE {
        return Err(PgcBrowseError::InvalidPage);
    }
    Ok(page)
}

fn validate_next_page(requested_page: u32, index: &PgcIndexPage) -> Result<u32, PgcBrowseError> {
    if index.kind != PgcIndexKind::Movie || index.page != requested_page {
        return Err(PgcBrowseError::InvalidUpstreamPagination);
    }
    match (index.has_next, index.next_page) {
        (false, None) => Ok(0),
        (true, Some(next_page)) if next_page > index.page => {
            if next_page > MAX_MOVIE_PAGE {
                Ok(0)
            } else {
                Ok(next_page)
            }
        }
        _ => Err(PgcBrowseError::InvalidUpstreamPagination),
    }
}

#[cfg(test)]
mod tests {
    use std::{
        sync::{
            Arc, Mutex,
            atomic::{AtomicUsize, Ordering},
        },
        time::Duration,
    };

    use bbdown_core::{
        BiliClient, EndpointConfig, PgcIndexKind, PgcIndexOrder, PgcIndexPage, PgcIndexSort,
    };
    use tokio::{
        io::{AsyncReadExt, AsyncWriteExt},
        net::{TcpListener, TcpStream},
        task::{JoinHandle, JoinSet},
    };

    use super::{
        BilibiliMovieOrder, BilibiliPgcBrowse, ListBilibiliMoviesRequest, MAX_MOVIE_PAGE,
        MOVIE_PAGE_SIZE, PgcBrowseError, anonymous_client_config, normalize_movie_page,
        validate_next_page,
    };

    #[derive(Clone, Debug)]
    struct CapturedRequest {
        target: String,
        has_cookie: bool,
        has_authorization: bool,
        has_proxy_authorization: bool,
    }

    async fn fixture_server(
        responses: Vec<&'static str>,
        response_delay: Duration,
    ) -> (String, JoinHandle<(Vec<CapturedRequest>, usize)>) {
        let listener = TcpListener::bind("127.0.0.1:0")
            .await
            .expect("fixture listener should bind");
        let address = listener
            .local_addr()
            .expect("fixture listener should have an address");
        let server = tokio::spawn(async move {
            let active = Arc::new(AtomicUsize::new(0));
            let peak = Arc::new(AtomicUsize::new(0));
            let captured = Arc::new(Mutex::new(Vec::new()));
            let mut handlers = JoinSet::new();

            for body in responses {
                let (stream, _) = listener
                    .accept()
                    .await
                    .expect("fixture request should arrive");
                let active = Arc::clone(&active);
                let peak = Arc::clone(&peak);
                let captured = Arc::clone(&captured);
                handlers.spawn(async move {
                    serve_request(stream, body, response_delay, active, peak, captured).await;
                });
            }

            while handlers.join_next().await.is_some() {}
            let captured = Arc::try_unwrap(captured)
                .expect("fixture requests should be released")
                .into_inner()
                .expect("fixture request lock should be healthy");
            (captured, peak.load(Ordering::SeqCst))
        });
        (format!("http://{address}"), server)
    }

    async fn serve_request(
        mut stream: TcpStream,
        body: &'static str,
        response_delay: Duration,
        active: Arc<AtomicUsize>,
        peak: Arc<AtomicUsize>,
        captured: Arc<Mutex<Vec<CapturedRequest>>>,
    ) {
        let mut request = Vec::new();
        let mut chunk = [0_u8; 1024];
        loop {
            let read = stream
                .read(&mut chunk)
                .await
                .expect("fixture request should be readable");
            if read == 0 {
                break;
            }
            request.extend_from_slice(&chunk[..read]);
            if request.windows(4).any(|window| window == b"\r\n\r\n") {
                break;
            }
        }

        let request = String::from_utf8_lossy(&request);
        let mut lines = request.lines();
        let target = lines
            .next()
            .and_then(|line| line.split_whitespace().nth(1))
            .unwrap_or_default()
            .to_owned();
        let headers = lines.map(str::to_ascii_lowercase).collect::<Vec<_>>();
        captured
            .lock()
            .expect("fixture request lock should be healthy")
            .push(CapturedRequest {
                target,
                has_cookie: headers.iter().any(|line| line.starts_with("cookie:")),
                has_authorization: headers
                    .iter()
                    .any(|line| line.starts_with("authorization:")),
                has_proxy_authorization: headers
                    .iter()
                    .any(|line| line.starts_with("proxy-authorization:")),
            });

        let in_flight = active.fetch_add(1, Ordering::SeqCst) + 1;
        peak.fetch_max(in_flight, Ordering::SeqCst);
        tokio::time::sleep(response_delay).await;
        let response = format!(
            "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
            body.len()
        );
        stream
            .write_all(response.as_bytes())
            .await
            .expect("fixture response should be written");
        active.fetch_sub(1, Ordering::SeqCst);
    }

    fn fixture_browse(base_url: &str) -> BilibiliPgcBrowse {
        let endpoints = EndpointConfig::default().with_pgc_base(base_url);
        BilibiliPgcBrowse::with_client(BiliClient::new(anonymous_client_config(endpoints)))
    }

    fn index_fixture(page: u32, has_next: bool) -> &'static str {
        if page == 1 && has_next {
            r#"{"code":0,"data":{"has_next":1,"list":[{"season_id":51,"title":"Film One","subTitle":"Feature"}],"num":1,"size":20,"total":21}}"#
        } else {
            r#"{"code":0,"data":{"has_next":0,"list":[{"season_id":52,"title":"Film Two","subTitle":"Classic"}],"num":2,"size":20,"total":21}}"#
        }
    }

    #[tokio::test]
    async fn timetable_fixture_preserves_days_and_uses_publication_details_without_credentials() {
        let body = r#"{"code":0,"message":"success","result":{"latest":[],"timeline":[{"date":"2026-12-21","date_ts":1797811200,"day_of_week":1,"is_today":1,"episodes":[{"episode_id":10,"season_id":100,"title":"Anime One","pub_index":"Episode 1","pub_time":"12:30","pub_ts":1797856200,"published":1,"delay":0,"delay_index":null,"delay_reason":null,"cover":null,"ep_cover":null}]},{"date":"2026-12-22","date_ts":1797897600,"day_of_week":2,"is_today":0,"episodes":[{"episode_id":11,"season_id":101,"title":"Anime Two","pub_index":"Episode 2","pub_time":"18:00","pub_ts":1797962400,"published":0,"delay":0,"delay_index":null,"delay_reason":null,"cover":null,"ep_cover":null}]}]}}"#;
        let (base_url, server) = fixture_server(vec![body], Duration::ZERO).await;
        let browse = fixture_browse(&base_url);

        let timetable = browse
            .anime_timetable()
            .await
            .expect("fixture timetable should map");
        assert_eq!(2, timetable.days.len());
        assert_eq!("2026-12-21", timetable.days[0].date);
        assert!(timetable.days[0].is_today);
        assert_eq!(100, timetable.days[0].titles[0].season_id);
        assert_eq!("Anime One", timetable.days[0].titles[0].title);
        assert_eq!("Episode 1 | 12:30", timetable.days[0].titles[0].subtitle);
        assert_eq!(10, timetable.days[0].titles[0].episode_id);
        assert_eq!("2026-12-22", timetable.days[1].date);
        assert_eq!("Episode 2 | 18:00", timetable.days[1].titles[0].subtitle);
        assert_eq!(0, timetable.days[1].titles[0].episode_id);

        let (requests, peak) = server.await.expect("fixture server should finish");
        assert_eq!(1, requests.len());
        assert_eq!("/pgc/web/timeline/v2?season_type=1", requests[0].target);
        assert!(!requests[0].has_cookie);
        assert!(!requests[0].has_authorization);
        assert!(!requests[0].has_proxy_authorization);
        assert_eq!(1, peak);
    }

    #[tokio::test]
    async fn movie_pages_use_upstream_pagination_and_fixed_upstream_bounded_size() {
        let (base_url, server) = fixture_server(
            vec![index_fixture(1, true), index_fixture(2, false)],
            Duration::ZERO,
        )
        .await;
        let browse = fixture_browse(&base_url);

        let first = browse
            .movies(ListBilibiliMoviesRequest::default())
            .await
            .expect("page zero should select one");
        assert_eq!(51, first.titles[0].season_id);
        assert_eq!("Film One", first.titles[0].title);
        assert_eq!("Feature", first.titles[0].subtitle);
        assert_eq!(2, first.next_page);

        let final_page = browse
            .movies(ListBilibiliMoviesRequest {
                page: 2,
                ..Default::default()
            })
            .await
            .expect("second page should map");
        assert_eq!(52, final_page.titles[0].season_id);
        assert_eq!(0, final_page.next_page);

        let (requests, _) = server.await.expect("fixture server should finish");
        assert_eq!(2, requests.len());
        assert!(requests[0].target.contains("season_type=2"));
        assert!(requests[0].target.contains("page=1"));
        assert!(requests[0].target.contains("pagesize=20"));
        assert!(requests[1].target.contains("page=2"));
        assert!(requests[1].target.contains("pagesize=20"));
        assert!(requests.iter().all(|request| !request.has_cookie));
        assert!(requests.iter().all(|request| !request.has_authorization));
        assert!(
            requests
                .iter()
                .all(|request| !request.has_proxy_authorization)
        );
    }

    #[tokio::test]
    async fn movie_filters_map_options_and_apply_to_the_index() {
        let conditions = r#"{"code":0,"data":{"filter":[{"field":"area","name":"Region","values":[{"keyword":"-1","name":"All"},{"keyword":"2","name":"Japan"}]},{"field":"style_id","name":"Genre","values":[{"keyword":"15","name":"Drama"}]},{"field":"release_date","name":"Year","values":[{"keyword":"2025","name":"2025"}]}],"order":[]}}"#;
        let (base_url, server) =
            fixture_server(vec![conditions, index_fixture(1, true)], Duration::ZERO).await;
        let browse = fixture_browse(&base_url);
        let filters = browse
            .movie_filters()
            .await
            .expect("movie filters should map");
        assert_eq!(1, filters.areas.len());
        assert_eq!("Japan", filters.areas[0].label);
        assert_eq!("15", filters.genres[0].value);
        assert_eq!("2025", filters.release_dates[0].value);

        browse
            .movies(ListBilibiliMoviesRequest {
                area: filters.areas[0].value.clone(),
                genre: filters.genres[0].value.clone(),
                release_date: filters.release_dates[0].value.clone(),
                order: BilibiliMovieOrder::Score as i32,
                ..Default::default()
            })
            .await
            .expect("filtered page should map");
        let (requests, _) = server.await.expect("fixture server should finish");
        assert!(
            requests[0]
                .target
                .starts_with("/pgc/season/index/condition?")
        );
        for query in ["order=4", "area=2", "style_id=15", "release_date=2025"] {
            assert!(requests[1].target.contains(query));
        }
    }

    #[tokio::test]
    async fn mixed_upstream_movie_page_is_not_an_empty_catalog_or_network_failure() {
        let mixed = r#"{"code":0,"data":{"has_next":1,"list":[{"season_id":10,"season_type":2,"title":"Film"},{"season_id":11,"season_type":1,"title":"Anime"}],"num":1,"size":20,"total":21}}"#;
        let (base_url, server) = fixture_server(vec![mixed], Duration::ZERO).await;
        let result = fixture_browse(&base_url)
            .movies(ListBilibiliMoviesRequest::default())
            .await;
        assert!(matches!(
            result,
            Err(PgcBrowseError::InvalidUpstreamMovieIndex)
        ));
        server.await.expect("fixture server should finish");
    }

    #[test]
    fn movie_page_cap_and_upstream_cursors_reject_invalid_or_backward_values() {
        assert_eq!(Ok(1), normalize_movie_page(0));
        assert_eq!(Ok(MAX_MOVIE_PAGE), normalize_movie_page(MAX_MOVIE_PAGE));
        assert_eq!(
            Err(PgcBrowseError::InvalidPage),
            normalize_movie_page(MAX_MOVIE_PAGE + 1)
        );

        let mut index = PgcIndexPage {
            kind: PgcIndexKind::Movie,
            order: PgcIndexOrder::Play,
            sort: PgcIndexSort::Descending,
            page: 10,
            page_size: u32::from(MOVIE_PAGE_SIZE),
            has_next: true,
            next_page: Some(9),
            total: 0,
            items: Vec::new(),
        };
        assert_eq!(
            Err(PgcBrowseError::InvalidUpstreamPagination),
            validate_next_page(10, &index)
        );

        index.next_page = Some(10);
        assert_eq!(
            Err(PgcBrowseError::InvalidUpstreamPagination),
            validate_next_page(10, &index)
        );

        index.page = 11;
        index.next_page = Some(12);
        assert_eq!(
            Err(PgcBrowseError::InvalidUpstreamPagination),
            validate_next_page(10, &index)
        );

        index.page = MAX_MOVIE_PAGE;
        index.next_page = Some(MAX_MOVIE_PAGE + 1);
        assert_eq!(Ok(0), validate_next_page(MAX_MOVIE_PAGE, &index));
    }

    #[tokio::test]
    async fn concurrent_movie_browse_is_capped_across_cloned_services() {
        let body = index_fixture(2, false);
        let (base_url, server) = fixture_server(vec![body; 4], Duration::from_millis(50)).await;
        let browse = fixture_browse(&base_url);
        let mut requests = JoinSet::new();
        for _ in 0..4 {
            let browse = browse.clone();
            requests.spawn(async move {
                browse
                    .movies(ListBilibiliMoviesRequest {
                        page: 2,
                        ..Default::default()
                    })
                    .await
            });
        }
        while let Some(result) = requests.join_next().await {
            result
                .expect("movie browse task should finish")
                .expect("fixture page should map");
        }

        let (requests, peak) = server.await.expect("fixture server should finish");
        assert_eq!(4, requests.len());
        assert_eq!(2, peak);
    }
}

use std::{collections::HashSet, sync::Arc, time::Duration};

use bbdown_core::{
    BiliClient, ClientConfig, Credentials, EndpointConfig, PGC_INDEX_MAX_PAGE_SIZE,
    PgcIndexFilterSelection, PgcIndexKind, PgcIndexOrder, PgcIndexPage, PgcIndexQuery,
    PgcSearchItem, PgcSearchKind, PgcSearchPage, PgcSearchQuery, PgcTimetable, PgcTimetableKind,
    RestrictedAreaConfig,
};
use tokio::sync::Semaphore;

use crate::generated::tvos_net_player::v1::{
    BilibiliAnimeTimetable, BilibiliAnimeTimetableDay, BilibiliMovieFilterOption,
    BilibiliMovieFilters, BilibiliMovieOrder, BilibiliMoviePage, BilibiliPgcFilterGroup,
    BilibiliPgcFilterOption, BilibiliPgcIndexFilters, BilibiliPgcIndexKind, BilibiliPgcIndexOrder,
    BilibiliPgcIndexPage, BilibiliPgcOrderOption, BilibiliPgcSearchPage, BilibiliPgcSearchScope,
    BilibiliPgcTitle, GetBilibiliPgcIndexFiltersRequest, ListBilibiliMoviesRequest,
    ListBilibiliPgcIndexRequest, SearchBilibiliPgcRequest,
};

const MAX_INDEX_PAGE: u32 = 1_000;
const MAX_SEARCH_PAGE: u32 = 50;
const MAX_INDEX_FILTERS: usize = 32;
const INDEX_PAGE_SIZE: u8 = 20;
const _: () = assert!(INDEX_PAGE_SIZE <= PGC_INDEX_MAX_PAGE_SIZE);
const MAX_CONCURRENT_PGC_BROWSE_REQUESTS: usize = 2;
const PGC_BROWSE_REQUEST_TIMEOUT: Duration = Duration::from_secs(15);

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum PgcBrowseError {
    InvalidPage,
    InvalidFilter,
    InvalidSearchQuery,
    InvalidUpstreamPagination,
    InvalidUpstreamIndex,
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
        let requested_page = normalize_index_page(request.page)?;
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
            .map_err(map_index_error)?;
        let next_page = validate_next_page(PgcIndexKind::Movie, requested_page, &index)?;
        Ok(BilibiliMoviePage {
            titles: index
                .items
                .into_iter()
                .map(|item| BilibiliPgcTitle {
                    season_id: item.season_id,
                    title: item.title,
                    subtitle: item.subtitle.unwrap_or_default(),
                    episode_id: 0,
                    season_type: u32::from(PgcIndexKind::Movie.season_type()),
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
            let mut seen = HashSet::new();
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

    pub(crate) async fn pgc_index(
        &self,
        request: ListBilibiliPgcIndexRequest,
    ) -> Result<BilibiliPgcIndexPage, PgcBrowseError> {
        let kind = map_proto_index_kind(request.kind)?;
        let requested_page = normalize_index_page(request.page)?;
        let query = pgc_index_query(kind, request, requested_page)?;
        let _permit = self
            .permits
            .acquire()
            .await
            .map_err(|_| PgcBrowseError::UpstreamUnavailable)?;
        let index = self
            .client
            .pgc_index(query)
            .await
            .map_err(map_index_error)?;
        let next_page = validate_next_page(kind, requested_page, &index)?;
        Ok(BilibiliPgcIndexPage {
            titles: index
                .items
                .into_iter()
                .map(|item| BilibiliPgcTitle {
                    season_id: item.season_id,
                    title: item.title,
                    subtitle: index_item_subtitle(
                        item.subtitle.as_deref(),
                        item.index_show.as_deref(),
                        item.score.as_deref(),
                    ),
                    episode_id: 0,
                    season_type: u32::from(kind.season_type()),
                })
                .collect(),
            next_page,
        })
    }

    pub(crate) async fn pgc_index_filters(
        &self,
        request: GetBilibiliPgcIndexFiltersRequest,
    ) -> Result<BilibiliPgcIndexFilters, PgcBrowseError> {
        let kind = map_proto_index_kind(request.kind)?;
        let _permit = self
            .permits
            .acquire()
            .await
            .map_err(|_| PgcBrowseError::UpstreamUnavailable)?;
        let conditions = self
            .client
            .pgc_index_conditions(kind)
            .await
            .map_err(|_| PgcBrowseError::UpstreamUnavailable)?;

        let mut seen_fields = HashSet::new();
        let mut groups = Vec::new();
        for group in conditions.filters {
            if !kind.supports_filter_field(&group.field)
                || group.name.trim().is_empty()
                || !seen_fields.insert(group.field.clone())
            {
                continue;
            }
            let mut seen_values = HashSet::new();
            let options: Vec<BilibiliPgcFilterOption> = group
                .values
                .into_iter()
                .filter_map(|value| {
                    if matches!(value.keyword.as_str(), "" | "-1")
                        || value.name.trim().is_empty()
                        || !seen_values.insert(value.keyword.clone())
                    {
                        return None;
                    }
                    Some(BilibiliPgcFilterOption {
                        value: value.keyword,
                        label: value.name,
                    })
                })
                .collect();
            if !options.is_empty() {
                groups.push(BilibiliPgcFilterGroup {
                    field: group.field,
                    label: group.name,
                    options,
                });
            }
        }

        let mut seen_orders = HashSet::new();
        let mut orders = Vec::new();
        for option in conditions.orders {
            let Some(core_order) = PgcIndexOrder::parse_api_field(&option.field) else {
                continue;
            };
            if !core_order.supports(kind) || option.name.trim().is_empty() {
                continue;
            }
            let proto_order = map_core_index_order(core_order) as i32;
            if seen_orders.insert(proto_order) {
                orders.push(BilibiliPgcOrderOption {
                    order: proto_order,
                    label: option.name,
                });
            }
        }

        Ok(BilibiliPgcIndexFilters { groups, orders })
    }

    pub(crate) async fn search_pgc(
        &self,
        request: SearchBilibiliPgcRequest,
    ) -> Result<BilibiliPgcSearchPage, PgcBrowseError> {
        let keyword = request.keyword.trim();
        if keyword.is_empty() || keyword.len() > 200 || keyword.chars().any(char::is_control) {
            return Err(PgcBrowseError::InvalidSearchQuery);
        }
        let requested_page = normalize_search_page(request.page)?;
        let scope = BilibiliPgcSearchScope::try_from(request.scope)
            .map_err(|_| PgcBrowseError::InvalidSearchQuery)?;

        let _permit = self
            .permits
            .acquire()
            .await
            .map_err(|_| PgcBrowseError::UpstreamUnavailable)?;

        match scope {
            BilibiliPgcSearchScope::Anime => {
                let page = self
                    .fetch_search_kind(PgcSearchKind::Bangumi, keyword, requested_page)
                    .await?;
                Ok(map_single_search_page(page, requested_page, |item| {
                    item.season_type.is_none_or(|st| matches!(st, 1 | 4))
                }))
            }
            BilibiliPgcSearchScope::Movie => {
                let page = self
                    .fetch_search_kind(PgcSearchKind::FilmAndTv, keyword, requested_page)
                    .await?;
                Ok(map_single_search_page(page, requested_page, |item| {
                    item.season_type == Some(2)
                }))
            }
            BilibiliPgcSearchScope::Documentary => {
                let page = self
                    .fetch_search_kind(PgcSearchKind::FilmAndTv, keyword, requested_page)
                    .await?;
                Ok(map_single_search_page(page, requested_page, |item| {
                    item.season_type == Some(3)
                }))
            }
            BilibiliPgcSearchScope::FilmAndTv => {
                let page = self
                    .fetch_search_kind(PgcSearchKind::FilmAndTv, keyword, requested_page)
                    .await?;
                Ok(map_single_search_page(page, requested_page, |_| true))
            }
            BilibiliPgcSearchScope::All => {
                let bangumi = self
                    .fetch_search_kind(PgcSearchKind::Bangumi, keyword, requested_page)
                    .await?;
                let film_and_tv = self
                    .fetch_search_kind(PgcSearchKind::FilmAndTv, keyword, requested_page)
                    .await?;
                Ok(merge_search_pages(bangumi, film_and_tv, requested_page))
            }
        }
    }

    async fn fetch_search_kind(
        &self,
        kind: PgcSearchKind,
        keyword: &str,
        page: u32,
    ) -> Result<PgcSearchPage, PgcBrowseError> {
        let query = PgcSearchQuery::new(kind, keyword).with_page(page);
        self.client
            .search_pgc(query)
            .await
            .map_err(|error| match error {
                bbdown_core::Error::InvalidInput(message)
                    if message.contains("keyword") || message.contains("page must") =>
                {
                    PgcBrowseError::InvalidSearchQuery
                }
                bbdown_core::Error::InvalidInput(_)
                | bbdown_core::Error::Json(_)
                | bbdown_core::Error::MissingField(_) => PgcBrowseError::InvalidUpstreamIndex,
                _ => PgcBrowseError::UpstreamUnavailable,
            })
    }
}

fn map_index_error(error: bbdown_core::Error) -> PgcBrowseError {
    match error {
        bbdown_core::Error::Unsupported(_) => PgcBrowseError::InvalidFilter,
        bbdown_core::Error::InvalidInput(_)
        | bbdown_core::Error::Json(_)
        | bbdown_core::Error::MissingField(_) => PgcBrowseError::InvalidUpstreamIndex,
        _ => PgcBrowseError::UpstreamUnavailable,
    }
}

fn map_proto_index_kind(raw: i32) -> Result<PgcIndexKind, PgcBrowseError> {
    match BilibiliPgcIndexKind::try_from(raw) {
        Ok(BilibiliPgcIndexKind::Anime) => Ok(PgcIndexKind::Anime),
        Ok(BilibiliPgcIndexKind::Movie) => Ok(PgcIndexKind::Movie),
        Ok(BilibiliPgcIndexKind::Documentary) => Ok(PgcIndexKind::Documentary),
        Ok(BilibiliPgcIndexKind::Guochuang) => Ok(PgcIndexKind::Guochuang),
        Ok(BilibiliPgcIndexKind::Unspecified) | Err(_) => Err(PgcBrowseError::InvalidFilter),
    }
}

fn map_proto_index_order(raw: i32) -> Result<PgcIndexOrder, PgcBrowseError> {
    match BilibiliPgcIndexOrder::try_from(raw) {
        Ok(BilibiliPgcIndexOrder::Popular) => Ok(PgcIndexOrder::Play),
        Ok(BilibiliPgcIndexOrder::RecentlyUpdated) => Ok(PgcIndexOrder::Updated),
        Ok(BilibiliPgcIndexOrder::Score) => Ok(PgcIndexOrder::Score),
        Ok(BilibiliPgcIndexOrder::ReleaseDate) => Ok(PgcIndexOrder::ReleaseDate),
        Ok(BilibiliPgcIndexOrder::StartDate) => Ok(PgcIndexOrder::StartDate),
        Ok(BilibiliPgcIndexOrder::Follow) => Ok(PgcIndexOrder::Follow),
        Ok(BilibiliPgcIndexOrder::Danmaku) => Ok(PgcIndexOrder::Danmaku),
        Err(_) => Err(PgcBrowseError::InvalidFilter),
    }
}

fn map_core_index_order(order: PgcIndexOrder) -> BilibiliPgcIndexOrder {
    match order {
        PgcIndexOrder::Play => BilibiliPgcIndexOrder::Popular,
        PgcIndexOrder::Updated => BilibiliPgcIndexOrder::RecentlyUpdated,
        PgcIndexOrder::Score => BilibiliPgcIndexOrder::Score,
        PgcIndexOrder::ReleaseDate => BilibiliPgcIndexOrder::ReleaseDate,
        PgcIndexOrder::StartDate => BilibiliPgcIndexOrder::StartDate,
        PgcIndexOrder::Follow => BilibiliPgcIndexOrder::Follow,
        PgcIndexOrder::Danmaku => BilibiliPgcIndexOrder::Danmaku,
        _ => BilibiliPgcIndexOrder::Popular,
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
        Err(_) => return Err(PgcBrowseError::InvalidFilter),
    };
    let filter = |value: String| {
        if value.is_empty() {
            Ok(None)
        } else if value.len() > 256 || value.chars().any(char::is_control) {
            Err(PgcBrowseError::InvalidFilter)
        } else {
            Ok(Some(value))
        }
    };
    Ok(PgcIndexQuery::new(PgcIndexKind::Movie)
        .with_page(page)
        .with_page_size(INDEX_PAGE_SIZE)
        .with_order(order)
        .with_filters(PgcIndexFilterSelection {
            area: filter(request.area)?,
            style_id: filter(request.genre)?,
            release_date: filter(request.release_date)?,
            season_status: None,
            ..PgcIndexFilterSelection::default()
        }))
}

fn pgc_index_query(
    kind: PgcIndexKind,
    request: ListBilibiliPgcIndexRequest,
    page: u32,
) -> Result<PgcIndexQuery, PgcBrowseError> {
    let order = map_proto_index_order(request.order)?;
    if !order.supports(kind) {
        return Err(PgcBrowseError::InvalidFilter);
    }
    if request.filters.len() > MAX_INDEX_FILTERS {
        return Err(PgcBrowseError::InvalidFilter);
    }
    let mut selection = PgcIndexFilterSelection::default();
    let mut seen_fields = HashSet::new();
    for entry in request.filters {
        if entry.value.is_empty() {
            continue;
        }
        if !kind.supports_filter_field(&entry.field)
            || !seen_fields.insert(entry.field.clone())
            || entry.value.len() > 256
            || entry.value.chars().any(char::is_control)
        {
            return Err(PgcBrowseError::InvalidFilter);
        }
        selection
            .set_field(&entry.field, entry.value)
            .map_err(|_| PgcBrowseError::InvalidFilter)?;
    }
    Ok(PgcIndexQuery::new(kind)
        .with_page(page)
        .with_page_size(INDEX_PAGE_SIZE)
        .with_order(order)
        .with_filters(selection))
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
                        season_type: u32::from(PgcIndexKind::Anime.season_type()),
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

fn index_item_subtitle(
    subtitle: Option<&str>,
    index_show: Option<&str>,
    score: Option<&str>,
) -> String {
    let mut parts = Vec::new();
    if let Some(value) = subtitle.map(str::trim).filter(|value| !value.is_empty()) {
        parts.push(value.to_owned());
    }
    if let Some(value) = index_show.map(str::trim).filter(|value| !value.is_empty())
        && !parts.iter().any(|existing| existing == value)
    {
        parts.push(value.to_owned());
    }
    if let Some(value) = score.map(str::trim).filter(|value| !value.is_empty()) {
        parts.push(format!("{value}★"));
    }
    parts.join(" | ")
}

fn search_item_to_title(item: PgcSearchItem) -> BilibiliPgcTitle {
    let mut parts = Vec::new();
    if let Some(type_name) = item
        .season_type_name
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty())
    {
        parts.push(type_name.to_owned());
    }
    if let Some(index_show) = item
        .index_show
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty())
    {
        parts.push(index_show.to_owned());
    }
    if let Some(score) = item
        .score
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty())
    {
        parts.push(format!("{score}★"));
    }
    if let Some(areas) = item
        .areas
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty())
    {
        parts.push(areas.to_owned());
    }
    BilibiliPgcTitle {
        season_id: item.season_id,
        title: item.title,
        subtitle: parts.join(" | "),
        episode_id: 0,
        season_type: u32::from(item.season_type.unwrap_or_default()),
    }
}

fn map_single_search_page(
    page: PgcSearchPage,
    requested_page: u32,
    predicate: impl Fn(&PgcSearchItem) -> bool,
) -> BilibiliPgcSearchPage {
    if page.page != requested_page {
        return BilibiliPgcSearchPage {
            titles: Vec::new(),
            next_page: 0,
            total: page.total,
        };
    }
    let next_page = match page.next_page {
        Some(next) if next > requested_page && next <= MAX_SEARCH_PAGE => next,
        _ => 0,
    };
    BilibiliPgcSearchPage {
        titles: page
            .items
            .into_iter()
            .filter(predicate)
            .map(search_item_to_title)
            .collect(),
        next_page,
        total: page.total,
    }
}

fn merge_search_pages(
    bangumi: PgcSearchPage,
    film_and_tv: PgcSearchPage,
    requested_page: u32,
) -> BilibiliPgcSearchPage {
    let mut seen = HashSet::new();
    let mut titles = Vec::new();
    let mut has_next = false;

    for page in [&bangumi, &film_and_tv] {
        if page.page == requested_page {
            if let Some(next) = page.next_page
                && next > requested_page
                && next <= MAX_SEARCH_PAGE
            {
                has_next = true;
            }
            for item in &page.items {
                if seen.insert(item.season_id) {
                    titles.push(search_item_to_title(item.clone()));
                }
            }
        }
    }

    let next_page = if has_next {
        requested_page
            .checked_add(1)
            .filter(|next| *next <= MAX_SEARCH_PAGE)
            .unwrap_or(0)
    } else {
        0
    };
    BilibiliPgcSearchPage {
        titles,
        next_page,
        total: bangumi.total.saturating_add(film_and_tv.total),
    }
}

fn normalize_index_page(page: u32) -> Result<u32, PgcBrowseError> {
    let page = if page == 0 { 1 } else { page };
    if page > MAX_INDEX_PAGE {
        return Err(PgcBrowseError::InvalidPage);
    }
    Ok(page)
}

fn normalize_search_page(page: u32) -> Result<u32, PgcBrowseError> {
    let page = if page == 0 { 1 } else { page };
    if page > MAX_SEARCH_PAGE {
        return Err(PgcBrowseError::InvalidPage);
    }
    Ok(page)
}

fn validate_next_page(
    expected_kind: PgcIndexKind,
    requested_page: u32,
    index: &PgcIndexPage,
) -> Result<u32, PgcBrowseError> {
    if index.kind != expected_kind || index.page != requested_page {
        return Err(PgcBrowseError::InvalidUpstreamPagination);
    }
    match (index.has_next, index.next_page) {
        (false, None) => Ok(0),
        (true, Some(next_page)) if next_page > index.page => {
            if next_page > MAX_INDEX_PAGE {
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
        BilibiliMovieOrder, BilibiliPgcBrowse, BilibiliPgcIndexKind, BilibiliPgcIndexOrder,
        BilibiliPgcSearchScope, GetBilibiliPgcIndexFiltersRequest, INDEX_PAGE_SIZE,
        ListBilibiliMoviesRequest, ListBilibiliPgcIndexRequest, MAX_INDEX_PAGE, PgcBrowseError,
        SearchBilibiliPgcRequest, anonymous_client_config, normalize_index_page,
        validate_next_page,
    };
    use crate::generated::tvos_net_player::v1::BilibiliPgcFilterSelection;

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
        let endpoints = EndpointConfig::default()
            .with_api_base(base_url)
            .with_pgc_base(base_url);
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
        assert_eq!(1, timetable.days[0].titles[0].season_type);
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
        assert_eq!(2, first.titles[0].season_type);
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
    async fn mixed_upstream_movie_page_excludes_mismatched_rows_and_preserves_cursor() {
        let mixed = r#"{"code":0,"data":{"has_next":1,"list":[{"season_id":10,"season_type":2,"title":"Film"},{"season_id":11,"season_type":1,"title":"Anime"},{"season_id":12,"season_type":3,"title":"Doc"}],"num":1,"size":20,"total":21}}"#;
        let (base_url, server) = fixture_server(vec![mixed], Duration::ZERO).await;
        let page = fixture_browse(&base_url)
            .movies(ListBilibiliMoviesRequest::default())
            .await
            .expect("mixed page should exclude mismatched rows instead of failing");
        assert_eq!(1, page.titles.len());
        assert_eq!(10, page.titles[0].season_id);
        assert_eq!(2, page.next_page);
        server.await.expect("fixture server should finish");
    }

    #[tokio::test]
    async fn generic_pgc_index_and_filters_support_anime_and_documentary() {
        let anime_conditions = r#"{"code":0,"data":{"filter":[{"field":"year","name":"年份","values":[{"keyword":"-1","name":"全部"},{"keyword":"[2026,2027)","name":"2026"}]},{"field":"season_month","name":"季度","values":[{"keyword":"4","name":"4月"}]},{"field":"unknown","name":"忽略","values":[{"keyword":"1","name":"x"}]}],"order":[{"field":"3","name":"追番人数","sort":"0,1"},{"field":"5","name":"开播时间","sort":"0,1"}]}}"#;
        let anime_page = r#"{"code":0,"data":{"has_next":0,"list":[{"season_id":301,"season_type":1,"title":"Anime Season","index_show":"全12话","score":"9.6"}],"num":1,"size":20,"total":1}}"#;
        let doc_conditions = r#"{"code":0,"data":{"filter":[{"field":"producer_id","name":"出品","values":[{"keyword":"-1","name":"全部"},{"keyword":"4","name":"央视"}]},{"field":"style_id","name":"风格","values":[{"keyword":"10033","name":"历史"}]}],"order":[{"field":"2","name":"播放数量","sort":"0,1"},{"field":"1","name":"弹幕数量","sort":"0,1"}]}}"#;
        let doc_page = r#"{"code":0,"data":{"has_next":1,"list":[{"season_id":401,"season_type":3,"title":"Doc Series","index_show":"全6集","score":"9.5"}],"num":1,"size":20,"total":40}}"#;

        let (base_url, server) = fixture_server(
            vec![anime_conditions, anime_page, doc_conditions, doc_page],
            Duration::ZERO,
        )
        .await;
        let browse = fixture_browse(&base_url);

        let a_filters = browse
            .pgc_index_filters(GetBilibiliPgcIndexFiltersRequest {
                kind: BilibiliPgcIndexKind::Anime as i32,
            })
            .await
            .expect("anime filters should map");
        assert_eq!(2, a_filters.groups.len());
        assert_eq!("year", a_filters.groups[0].field);
        assert_eq!(2, a_filters.orders.len());
        assert_eq!(
            BilibiliPgcIndexOrder::Follow as i32,
            a_filters.orders[0].order
        );
        assert_eq!(
            BilibiliPgcIndexOrder::StartDate as i32,
            a_filters.orders[1].order
        );

        let a_result = browse
            .pgc_index(ListBilibiliPgcIndexRequest {
                kind: BilibiliPgcIndexKind::Anime as i32,
                page: 1,
                order: BilibiliPgcIndexOrder::StartDate as i32,
                filters: vec![BilibiliPgcFilterSelection {
                    field: "year".to_owned(),
                    value: "[2026,2027)".to_owned(),
                }],
            })
            .await
            .expect("anime index should map");
        assert_eq!(301, a_result.titles[0].season_id);
        assert_eq!(1, a_result.titles[0].season_type);
        assert_eq!("全12话 | 9.6★", a_result.titles[0].subtitle);

        let d_filters = browse
            .pgc_index_filters(GetBilibiliPgcIndexFiltersRequest {
                kind: BilibiliPgcIndexKind::Documentary as i32,
            })
            .await
            .expect("documentary filters should map");
        assert_eq!("producer_id", d_filters.groups[0].field);
        assert_eq!("央视", d_filters.groups[0].options[0].label);

        let d_result = browse
            .pgc_index(ListBilibiliPgcIndexRequest {
                kind: BilibiliPgcIndexKind::Documentary as i32,
                page: 1,
                order: BilibiliPgcIndexOrder::Danmaku as i32,
                filters: vec![BilibiliPgcFilterSelection {
                    field: "producer_id".to_owned(),
                    value: "4".to_owned(),
                }],
            })
            .await
            .expect("documentary index should map");
        assert_eq!(401, d_result.titles[0].season_id);
        assert_eq!(3, d_result.titles[0].season_type);
        assert_eq!(2, d_result.next_page);

        let (requests, _) = server.await.expect("fixture server should finish");
        assert!(requests[0].target.contains("season_type=1"));
        assert!(requests[1].target.contains("season_type=1"));
        assert!(requests[1].target.contains("order=5"));
        assert!(requests[2].target.contains("season_type=3"));
        assert!(requests[3].target.contains("season_type=3"));
        assert!(requests[3].target.contains("producer_id=4"));
    }

    #[tokio::test]
    async fn search_pgc_supports_scoped_and_merged_anonymous_queries() {
        let nav = r#"{"code":-101,"message":"nav","data":{"wbi_img":{"img_url":"https://i0.hdslb.com/bfs/wbi/0123456789abcdef0123456789abcdef.png","sub_url":"https://i0.hdslb.com/bfs/wbi/fedcba9876543210fedcba9876543210.png"}}}"#;
        let bangumi = r#"{"code":0,"data":{"page":1,"numResults":1,"numPages":1,"pagesize":20,"result":[{"type":"media_bangumi","season_id":28747,"media_id":28223043,"season_type":4,"season_type_name":"国创","title":"<em>凡人修仙传</em>","index_show":"更新至第205话","media_score":{"score":9.7},"areas":"中国大陆"}]}}"#;
        let film = r#"{"code":0,"data":{"page":1,"numResults":2,"numPages":2,"pagesize":20,"result":[{"type":"media_ft","season_id":48706,"season_type":2,"season_type_name":"电影","title":"<em>流浪地球</em>3","index_show":"敬请期待"},{"type":"media_ft","season_id":95645,"season_type":3,"season_type_name":"纪录片","title":"舌尖上的中国4","index_show":"全7集","media_score":{"score":9.4}}]}}"#;

        let (base_url, server) =
            fixture_server(vec![nav, bangumi, nav, film, nav, film], Duration::ZERO).await;
        let browse = fixture_browse(&base_url);

        let all = browse
            .search_pgc(SearchBilibiliPgcRequest {
                keyword: "中国".to_owned(),
                scope: BilibiliPgcSearchScope::All as i32,
                page: 1,
            })
            .await
            .expect("merged PGC search should map");
        assert_eq!(3, all.titles.len());
        assert_eq!(28747, all.titles[0].season_id);
        assert_eq!(48706, all.titles[1].season_id);
        assert_eq!(95645, all.titles[2].season_id);
        assert_eq!(2, all.next_page);
        assert_eq!(3, all.total);

        let doc_only = browse
            .search_pgc(SearchBilibiliPgcRequest {
                keyword: "舌尖上的中国".to_owned(),
                scope: BilibiliPgcSearchScope::Documentary as i32,
                page: 1,
            })
            .await
            .expect("documentary-scoped search should filter to season_type 3");
        assert_eq!(1, doc_only.titles.len());
        assert_eq!(95645, doc_only.titles[0].season_id);
        assert_eq!(3, doc_only.titles[0].season_type);
        assert_eq!("纪录片 | 全7集 | 9.4★", doc_only.titles[0].subtitle);

        let (requests, _) = server.await.expect("fixture server should finish");
        assert!(requests.iter().all(|request| !request.has_cookie));
    }

    #[test]
    fn index_page_cap_and_upstream_cursors_reject_invalid_or_backward_values() {
        assert_eq!(Ok(1), normalize_index_page(0));
        assert_eq!(Ok(MAX_INDEX_PAGE), normalize_index_page(MAX_INDEX_PAGE));
        assert_eq!(
            Err(PgcBrowseError::InvalidPage),
            normalize_index_page(MAX_INDEX_PAGE + 1)
        );

        let mut index = PgcIndexPage {
            kind: PgcIndexKind::Movie,
            order: PgcIndexOrder::Play,
            sort: PgcIndexSort::Descending,
            page: 10,
            page_size: u32::from(INDEX_PAGE_SIZE),
            has_next: true,
            next_page: Some(9),
            total: 0,
            items: Vec::new(),
        };
        assert_eq!(
            Err(PgcBrowseError::InvalidUpstreamPagination),
            validate_next_page(PgcIndexKind::Movie, 10, &index)
        );

        index.next_page = Some(10);
        assert_eq!(
            Err(PgcBrowseError::InvalidUpstreamPagination),
            validate_next_page(PgcIndexKind::Movie, 10, &index)
        );

        index.page = 11;
        index.next_page = Some(12);
        assert_eq!(
            Err(PgcBrowseError::InvalidUpstreamPagination),
            validate_next_page(PgcIndexKind::Movie, 10, &index)
        );

        index.page = MAX_INDEX_PAGE;
        index.next_page = Some(MAX_INDEX_PAGE + 1);
        assert_eq!(
            Ok(0),
            validate_next_page(PgcIndexKind::Movie, MAX_INDEX_PAGE, &index)
        );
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

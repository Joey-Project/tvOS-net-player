use std::{
    collections::{BTreeMap, BTreeSet, HashSet},
    ffi::{CStr, CString},
    io,
    path::{Component, Path, PathBuf},
};

const DEFAULT_PAGE_SIZE: usize = 100;
const MAX_PAGE_SIZE: usize = 200;
const MAX_DIRECTORY_ENTRIES_SCANNED: usize = 50_000;
const MAX_DIRECTORY_NAME_BYTES: usize = 255;
const MAX_RELATIVE_MEDIA_PATH_BYTES: usize = 4096;

pub(crate) struct MediaDirectoryChild {
    pub(crate) name: String,
    pub(crate) path: PathBuf,
}

pub(crate) struct LocalMediaEntryCandidate {
    pub(crate) name: String,
    pub(crate) relative_path: String,
    pub(crate) is_directory: bool,
}

pub(crate) fn resolve_allowed_base_index(
    allowed_bases: &[PathBuf],
    requested_path: &str,
) -> io::Result<usize> {
    let path = parse_absolute_path(requested_path)?;
    allowed_bases
        .iter()
        .enumerate()
        .filter(|(_, base)| path.starts_with(base))
        .max_by_key(|(_, base)| base.components().count())
        .map(|(index, _)| index)
        .ok_or_else(invalid_path)
}

pub(crate) fn list_immediate_directories(
    allowed_bases: &[PathBuf],
    requested_path: &str,
    after_name: &str,
    requested_page_size: u32,
) -> io::Result<(Vec<MediaDirectoryChild>, Option<String>)> {
    let path = parse_absolute_path(requested_path)?;
    validate_cursor(after_name)?;
    let base_index = resolve_allowed_base_index(allowed_bases, requested_path)?;
    let base = &allowed_bases[base_index];
    let relative_path = path.strip_prefix(base).map_err(|_| invalid_path())?;
    let directory = open_directory_beneath(base, relative_path)?;
    let page_size = match requested_page_size {
        0 => DEFAULT_PAGE_SIZE,
        value => (value as usize).min(MAX_PAGE_SIZE),
    };
    let names = list_child_directory_names(&directory, after_name, page_size)?;
    let has_more = names.len() > page_size;
    let page_names = names.into_iter().take(page_size).collect::<Vec<_>>();
    let next_after_name = has_more.then(|| {
        page_names
            .last()
            .expect("a non-empty lookahead implies a non-empty page")
            .clone()
    });
    let children = page_names
        .into_iter()
        .map(|name| MediaDirectoryChild {
            path: path.join(&name),
            name,
        })
        .collect();
    Ok((children, next_after_name))
}

pub(crate) fn list_immediate_local_media_entries(
    root: &Path,
    relative_directory: &str,
    after_name: &str,
    requested_page_size: u32,
    allowed_file_extensions: &HashSet<String>,
) -> io::Result<(Vec<LocalMediaEntryCandidate>, Option<String>)> {
    let relative_path = parse_relative_directory(relative_directory)?;
    validate_cursor(after_name)?;
    let directory = open_directory_beneath(root, &relative_path)?;
    let page_size = match requested_page_size {
        0 => DEFAULT_PAGE_SIZE,
        value => (value as usize).min(MAX_PAGE_SIZE),
    };
    let names = list_child_local_media_names(
        &directory,
        after_name,
        page_size,
        relative_directory.len(),
        allowed_file_extensions,
    )?;
    let has_more = names.len() > page_size;
    let page_names = names.into_iter().take(page_size).collect::<Vec<_>>();
    let next_after_name = has_more.then(|| {
        page_names
            .last()
            .expect("a non-empty lookahead implies a non-empty page")
            .0
            .clone()
    });
    let entries = page_names
        .into_iter()
        .map(|(name, is_directory)| LocalMediaEntryCandidate {
            relative_path: if relative_directory.is_empty() {
                name.clone()
            } else {
                format!("{relative_directory}/{name}")
            },
            name,
            is_directory,
        })
        .collect();
    Ok((entries, next_after_name))
}

pub(crate) fn validate_local_media_request(
    relative_directory: &str,
    after_name: &str,
) -> io::Result<()> {
    parse_relative_directory(relative_directory)?;
    validate_cursor(after_name)
}

fn parse_absolute_path(value: &str) -> io::Result<PathBuf> {
    if value.is_empty() || value.len() > 4096 || !value.starts_with('/') || value.contains('\0') {
        return Err(invalid_path());
    }
    if value != "/"
        && (value.ends_with('/')
            || value[1..]
                .split('/')
                .any(|component| component.is_empty() || component == "." || component == ".."))
    {
        return Err(invalid_path());
    }
    Ok(PathBuf::from(value))
}

fn parse_relative_directory(value: &str) -> io::Result<PathBuf> {
    if value.is_empty() {
        return Ok(PathBuf::new());
    }
    if value.len() > MAX_RELATIVE_MEDIA_PATH_BYTES
        || value.starts_with('/')
        || value.ends_with('/')
        || value.contains('\0')
        || value
            .split('/')
            .any(|component| component.is_empty() || component == "." || component == "..")
    {
        return Err(invalid_path());
    }
    Ok(PathBuf::from(value))
}

fn validate_cursor(value: &str) -> io::Result<()> {
    if value.len() > MAX_DIRECTORY_NAME_BYTES
        || value.contains('/')
        || value.contains('\0')
        || value == "."
        || value == ".."
    {
        return Err(invalid_path());
    }
    Ok(())
}

#[cfg(unix)]
fn open_directory_beneath(base: &Path, relative_path: &Path) -> io::Result<std::fs::File> {
    use std::os::fd::AsRawFd;

    let mut directory = open_absolute_directory_no_follow(base)?;
    for component in relative_path.components() {
        match component {
            Component::Normal(name) => {
                directory = open_directory_at(directory.as_raw_fd(), name)?;
            }
            _ => return Err(invalid_path()),
        }
    }
    Ok(directory)
}

#[cfg(not(unix))]
fn open_directory_beneath(_base: &Path, _relative_path: &Path) -> io::Result<std::fs::File> {
    Err(io::Error::new(
        io::ErrorKind::Unsupported,
        "secure directory browsing is not implemented on this platform",
    ))
}

#[cfg(unix)]
fn open_absolute_directory_no_follow(path: &Path) -> io::Result<std::fs::File> {
    use std::os::fd::AsRawFd;

    let mut directory = open_directory_at_path("/")?;
    for component in path.components() {
        match component {
            Component::RootDir => {}
            Component::Normal(name) => {
                directory = open_directory_at(directory.as_raw_fd(), name)?;
            }
            _ => return Err(invalid_path()),
        }
    }
    Ok(directory)
}

#[cfg(unix)]
fn open_directory_at_path(path: &str) -> io::Result<std::fs::File> {
    use std::os::{fd::FromRawFd, unix::ffi::OsStrExt};

    let path = CString::new(Path::new(path).as_os_str().as_bytes()).map_err(|_| invalid_path())?;
    // SAFETY: the path is a NUL-free absolute constant and open returns a fresh descriptor.
    let descriptor = unsafe {
        libc::open(
            path.as_ptr(),
            libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
        )
    };
    if descriptor < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: successful open transferred ownership of this descriptor to the caller.
    Ok(unsafe { std::fs::File::from_raw_fd(descriptor) })
}

#[cfg(unix)]
fn open_directory_at(
    parent_descriptor: std::os::fd::RawFd,
    name: &std::ffi::OsStr,
) -> io::Result<std::fs::File> {
    use std::os::{fd::FromRawFd, unix::ffi::OsStrExt};

    let name = CString::new(name.as_bytes()).map_err(|_| invalid_path())?;
    // SAFETY: parent_descriptor is borrowed from a live File and name is one NUL-free path component.
    let descriptor = unsafe {
        libc::openat(
            parent_descriptor,
            name.as_ptr(),
            libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
        )
    };
    if descriptor < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: successful openat transferred ownership of this descriptor to the caller.
    Ok(unsafe { std::fs::File::from_raw_fd(descriptor) })
}

#[cfg(unix)]
fn list_child_directory_names(
    directory: &std::fs::File,
    after_name: &str,
    page_size: usize,
) -> io::Result<Vec<String>> {
    use std::os::fd::{AsRawFd, IntoRawFd};

    let stream_file = directory.try_clone()?;
    let stream_descriptor = stream_file.into_raw_fd();
    // SAFETY: stream_descriptor is uniquely owned and transferred to fdopendir on success.
    let stream = unsafe { libc::fdopendir(stream_descriptor) };
    if stream.is_null() {
        let error = io::Error::last_os_error();
        // SAFETY: fdopendir failed, so it did not take ownership of stream_descriptor.
        unsafe { libc::close(stream_descriptor) };
        return Err(error);
    }
    let stream = DirectoryStream { stream };
    let mut names = BTreeSet::new();
    let mut entries_scanned = 0_usize;
    loop {
        set_errno(0);
        // SAFETY: stream remains open and is owned by DirectoryStream until this function exits.
        let entry = unsafe { libc::readdir(stream.stream) };
        if entry.is_null() {
            let error = io::Error::last_os_error();
            return if error.raw_os_error() == Some(0) {
                Ok(names.into_iter().collect())
            } else {
                Err(error)
            };
        }
        // SAFETY: readdir returns a live dirent whose d_name is NUL-terminated for this call.
        let bytes = unsafe { CStr::from_ptr((*entry).d_name.as_ptr()) }.to_bytes();
        if matches!(bytes, b"." | b"..") {
            continue;
        }
        entries_scanned = entries_scanned.saturating_add(1);
        if entries_scanned > MAX_DIRECTORY_ENTRIES_SCANNED {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "directory entry scan limit exceeded",
            ));
        }
        let Ok(name) = std::str::from_utf8(bytes) else {
            continue;
        };
        if !after_name.is_empty() && name <= after_name {
            continue;
        }
        let child_name = CString::new(bytes).map_err(|_| invalid_path())?;
        let child = match open_at_name(
            directory.as_raw_fd(),
            &child_name,
            libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
        ) {
            Ok(child) => child,
            Err(error)
                if is_missing_or_non_directory(&error)
                    || error.kind() == io::ErrorKind::PermissionDenied =>
            {
                continue;
            }
            Err(error) => return Err(error),
        };
        if !entry_still_names_open_directory(directory.as_raw_fd(), &child_name, &child)? {
            continue;
        }
        names.insert(name.to_owned());
        if names.len() > page_size + 1 {
            let last = names
                .iter()
                .next_back()
                .expect("the set is non-empty")
                .clone();
            names.remove(&last);
        }
    }
}

#[cfg(unix)]
fn list_child_local_media_names(
    directory: &std::fs::File,
    after_name: &str,
    page_size: usize,
    relative_directory_bytes: usize,
    allowed_file_extensions: &HashSet<String>,
) -> io::Result<Vec<(String, bool)>> {
    use std::os::fd::{AsRawFd, IntoRawFd};

    let stream_file = directory.try_clone()?;
    let stream_descriptor = stream_file.into_raw_fd();
    // SAFETY: stream_descriptor is uniquely owned and transferred to fdopendir on success.
    let stream = unsafe { libc::fdopendir(stream_descriptor) };
    if stream.is_null() {
        let error = io::Error::last_os_error();
        // SAFETY: fdopendir failed, so it did not take ownership of stream_descriptor.
        unsafe { libc::close(stream_descriptor) };
        return Err(error);
    }
    let stream = DirectoryStream { stream };
    let mut names = BTreeMap::new();
    let mut entries_scanned = 0_usize;
    loop {
        set_errno(0);
        // SAFETY: stream remains open and is owned by DirectoryStream until this function exits.
        let entry = unsafe { libc::readdir(stream.stream) };
        if entry.is_null() {
            let error = io::Error::last_os_error();
            return if error.raw_os_error() == Some(0) {
                Ok(names.into_iter().collect())
            } else {
                Err(error)
            };
        }
        // SAFETY: readdir returns a live dirent whose d_name is NUL-terminated for this call.
        let bytes = unsafe { CStr::from_ptr((*entry).d_name.as_ptr()) }.to_bytes();
        if matches!(bytes, b"." | b"..") {
            continue;
        }
        entries_scanned = entries_scanned.saturating_add(1);
        if entries_scanned > MAX_DIRECTORY_ENTRIES_SCANNED {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "directory entry scan limit exceeded",
            ));
        }
        let Ok(name) = std::str::from_utf8(bytes) else {
            continue;
        };
        if !after_name.is_empty() && name <= after_name {
            continue;
        }
        let separator_bytes = if relative_directory_bytes == 0 { 0 } else { 1 };
        let relative_path_bytes = relative_directory_bytes
            .saturating_add(separator_bytes)
            .saturating_add(name.len());
        if relative_path_bytes > MAX_RELATIVE_MEDIA_PATH_BYTES {
            continue;
        }
        let child_name = CString::new(bytes).map_err(|_| invalid_path())?;
        let child_stat = match stat_at_name(directory.as_raw_fd(), &child_name) {
            Ok(stat) => stat,
            Err(error)
                if error.kind() == io::ErrorKind::NotFound
                    || error.kind() == io::ErrorKind::PermissionDenied =>
            {
                continue;
            }
            Err(error) => return Err(error),
        };
        let file_type = child_stat.st_mode & libc::S_IFMT;
        let is_directory = if file_type == libc::S_IFDIR {
            let child = match open_at_name(
                directory.as_raw_fd(),
                &child_name,
                libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
            ) {
                Ok(child) => child,
                Err(error)
                    if is_missing_or_non_directory(&error)
                        || error.kind() == io::ErrorKind::PermissionDenied =>
                {
                    continue;
                }
                Err(error) => return Err(error),
            };
            if !entry_still_names_open_directory(directory.as_raw_fd(), &child_name, &child)? {
                continue;
            }
            true
        } else if file_type == libc::S_IFREG
            && has_allowed_media_extension(name, allowed_file_extensions)
        {
            false
        } else {
            continue;
        };
        names.insert(name.to_owned(), is_directory);
        if names.len() > page_size + 1 {
            let last = names
                .last_key_value()
                .expect("the map is non-empty")
                .0
                .clone();
            names.remove(&last);
        }
    }
}

#[cfg(not(unix))]
fn list_child_local_media_names(
    _directory: &std::fs::File,
    _after_name: &str,
    _page_size: usize,
    _relative_directory_bytes: usize,
    _allowed_file_extensions: &HashSet<String>,
) -> io::Result<Vec<(String, bool)>> {
    Err(io::Error::new(
        io::ErrorKind::Unsupported,
        "secure directory browsing is not implemented on this platform",
    ))
}

#[cfg(unix)]
fn stat_at_name(parent_descriptor: std::os::fd::RawFd, name: &CString) -> io::Result<libc::stat> {
    let mut metadata = std::mem::MaybeUninit::<libc::stat>::uninit();
    // SAFETY: parent_descriptor is live, name is a valid component, and metadata is writable.
    if unsafe {
        libc::fstatat(
            parent_descriptor,
            name.as_ptr(),
            metadata.as_mut_ptr(),
            libc::AT_SYMLINK_NOFOLLOW,
        )
    } != 0
    {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: fstatat succeeded and initialized metadata.
    Ok(unsafe { metadata.assume_init() })
}

fn has_allowed_media_extension(name: &str, allowed_file_extensions: &HashSet<String>) -> bool {
    Path::new(name)
        .extension()
        .map(|extension| format!(".{}", extension.to_string_lossy().to_lowercase()))
        .is_some_and(|extension| allowed_file_extensions.contains(&extension))
}

#[cfg(not(unix))]
fn list_child_directory_names(
    _directory: &std::fs::File,
    _after_name: &str,
    _page_size: usize,
) -> io::Result<Vec<String>> {
    Err(io::Error::new(
        io::ErrorKind::Unsupported,
        "secure directory browsing is not implemented on this platform",
    ))
}

#[cfg(unix)]
fn open_at_name(
    parent_descriptor: std::os::fd::RawFd,
    name: &CString,
    flags: i32,
) -> io::Result<std::fs::File> {
    use std::os::fd::FromRawFd;

    // SAFETY: parent_descriptor is borrowed from a live File and name is a valid C string.
    let descriptor = unsafe { libc::openat(parent_descriptor, name.as_ptr(), flags) };
    if descriptor < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: successful openat transferred ownership of this descriptor to the caller.
    Ok(unsafe { std::fs::File::from_raw_fd(descriptor) })
}

#[cfg(unix)]
fn entry_still_names_open_directory(
    parent_descriptor: std::os::fd::RawFd,
    name: &CString,
    opened: &std::fs::File,
) -> io::Result<bool> {
    use std::os::fd::AsRawFd;

    let mut opened_stat = std::mem::MaybeUninit::<libc::stat>::uninit();
    // SAFETY: opened_stat points to writable memory and opened is a live descriptor.
    if unsafe { libc::fstat(opened.as_raw_fd(), opened_stat.as_mut_ptr()) } != 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: fstat succeeded and initialized opened_stat.
    let opened_stat = unsafe { opened_stat.assume_init() };
    let mut named_stat = std::mem::MaybeUninit::<libc::stat>::uninit();
    // SAFETY: parent_descriptor is live, name is a valid component, and named_stat is writable.
    if unsafe {
        libc::fstatat(
            parent_descriptor,
            name.as_ptr(),
            named_stat.as_mut_ptr(),
            libc::AT_SYMLINK_NOFOLLOW,
        )
    } != 0
    {
        let error = io::Error::last_os_error();
        return if error.kind() == io::ErrorKind::NotFound {
            Ok(false)
        } else {
            Err(error)
        };
    }
    // SAFETY: fstatat succeeded and initialized named_stat.
    let named_stat = unsafe { named_stat.assume_init() };
    let opened_is_directory = opened_stat.st_mode & libc::S_IFMT == libc::S_IFDIR;
    let named_is_directory = named_stat.st_mode & libc::S_IFMT == libc::S_IFDIR;
    Ok(opened_is_directory
        && named_is_directory
        && opened_stat.st_dev == named_stat.st_dev
        && opened_stat.st_ino == named_stat.st_ino)
}

#[cfg(unix)]
fn is_missing_or_non_directory(error: &io::Error) -> bool {
    matches!(
        error.raw_os_error(),
        Some(libc::ENOENT) | Some(libc::ENOTDIR) | Some(libc::ELOOP)
    )
}

#[cfg(unix)]
struct DirectoryStream {
    stream: *mut libc::DIR,
}

#[cfg(unix)]
impl Drop for DirectoryStream {
    fn drop(&mut self) {
        // SAFETY: stream was returned by fdopendir and is owned by this wrapper.
        unsafe { libc::closedir(self.stream) };
    }
}

#[cfg(all(unix, target_vendor = "apple"))]
fn set_errno(value: i32) {
    // SAFETY: __error returns the calling thread's errno pointer on Apple platforms.
    unsafe { *libc::__error() = value };
}

#[cfg(all(unix, not(target_vendor = "apple")))]
fn set_errno(value: i32) {
    // SAFETY: __errno_location returns the calling thread's errno pointer on Unix CI.
    unsafe { *libc::__errno_location() = value };
}

fn invalid_path() -> io::Error {
    io::Error::new(
        io::ErrorKind::InvalidInput,
        "directory is outside the allowed locations or is not a canonical path",
    )
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::fs;

    #[test]
    fn lists_only_immediate_real_directories_with_bounded_pages() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("authorized");
        fs::create_dir_all(root.join("nested")).unwrap();
        for name in ["C", "A", "B"] {
            fs::create_dir(root.join(name)).unwrap();
        }
        fs::write(root.join("movie.mp4"), b"do not read").unwrap();
        let root = root.canonicalize().unwrap();

        let (first, next) =
            list_immediate_directories(std::slice::from_ref(&root), root.to_str().unwrap(), "", 2)
                .unwrap();
        assert_eq!(
            first
                .iter()
                .map(|child| child.name.as_str())
                .collect::<Vec<_>>(),
            ["A", "B"]
        );
        assert_eq!(first[0].path, root.join("A"));
        assert_eq!(next.as_deref(), Some("B"));

        let (second, next) =
            list_immediate_directories(std::slice::from_ref(&root), root.to_str().unwrap(), "B", 2)
                .unwrap();
        assert_eq!(
            second
                .iter()
                .map(|child| child.name.as_str())
                .collect::<Vec<_>>(),
            ["C", "nested"]
        );
        assert_eq!(next, None);
    }

    #[cfg(unix)]
    #[test]
    fn rejects_traversal_outside_roots_and_nested_symlinks() {
        use std::os::unix::fs::symlink;

        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("authorized");
        let private = temp.path().join("private");
        fs::create_dir_all(root.join("real")).unwrap();
        fs::create_dir_all(&private).unwrap();
        fs::write(private.join("secret.txt"), b"secret").unwrap();
        symlink(&private, root.join("alias")).unwrap();
        let root = root.canonicalize().unwrap();
        let private = private.canonicalize().unwrap();

        for invalid in [
            format!("{}/../private", root.display()),
            private.to_string_lossy().into_owned(),
            format!("{}/alias", root.display()),
            format!("{}/alias/secret.txt", root.display()),
        ] {
            assert!(
                list_immediate_directories(std::slice::from_ref(&root), &invalid, "", 100).is_err(),
                "unexpectedly accepted {invalid}"
            );
        }
        let (children, _) = list_immediate_directories(
            std::slice::from_ref(&root),
            root.to_str().unwrap(),
            "",
            100,
        )
        .unwrap();
        assert_eq!(
            children
                .iter()
                .map(|child| child.name.as_str())
                .collect::<Vec<_>>(),
            ["real"]
        );
    }

    #[test]
    fn lists_mixed_local_media_entries_with_bounded_name_cursors() {
        use std::os::unix::fs::symlink;

        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("library");
        let outside = temp.path().join("outside");
        fs::create_dir_all(root.join("01 Nested/Deep")).unwrap();
        fs::create_dir(root.join("00 Empty")).unwrap();
        fs::create_dir(&outside).unwrap();
        fs::write(root.join("02 Clip.MP4"), b"metadata only").unwrap();
        fs::write(root.join("03 Notes.txt"), b"not media").unwrap();
        fs::write(root.join("04 Track.mp3"), b"metadata only").unwrap();
        fs::write(outside.join("outside.mp4"), b"outside").unwrap();
        symlink(&outside, root.join("05 Linked Directory")).unwrap();
        symlink(outside.join("outside.mp4"), root.join("06 Linked.mp4")).unwrap();
        let root = root.canonicalize().unwrap();
        let allowed_extensions = [".mp4".to_owned(), ".mp3".to_owned()].into_iter().collect();

        let (first, next) =
            list_immediate_local_media_entries(&root, "", "", 2, &allowed_extensions).unwrap();
        assert_eq!(
            first
                .iter()
                .map(|entry| entry.name.as_str())
                .collect::<Vec<_>>(),
            ["00 Empty", "01 Nested"]
        );
        assert!(first.iter().all(|entry| entry.is_directory));
        assert_eq!("01 Nested", next.as_deref().unwrap());

        let (second, next) =
            list_immediate_local_media_entries(&root, "", "01 Nested", 2, &allowed_extensions)
                .unwrap();
        assert_eq!(
            second
                .iter()
                .map(|entry| entry.name.as_str())
                .collect::<Vec<_>>(),
            ["02 Clip.MP4", "04 Track.mp3"]
        );
        assert_eq!(
            second
                .iter()
                .map(|entry| entry.relative_path.as_str())
                .collect::<Vec<_>>(),
            ["02 Clip.MP4", "04 Track.mp3"]
        );
        assert!(second.iter().all(|entry| !entry.is_directory));
        assert!(next.is_none());

        let (nested, _) =
            list_immediate_local_media_entries(&root, "01 Nested", "", 20, &allowed_extensions)
                .unwrap();
        assert_eq!("Deep", nested[0].name);
        let (empty, _) =
            list_immediate_local_media_entries(&root, "00 Empty", "", 20, &allowed_extensions)
                .unwrap();
        assert!(empty.is_empty());
        let (deep_empty, _) = list_immediate_local_media_entries(
            &root,
            "01 Nested/Deep",
            "",
            20,
            &allowed_extensions,
        )
        .unwrap();
        assert!(deep_empty.is_empty());

        assert!(
            list_immediate_local_media_entries(&root, "../outside", "", 20, &allowed_extensions,)
                .is_err()
        );
        assert!(
            list_immediate_local_media_entries(
                &root,
                "05 Linked Directory",
                "",
                20,
                &allowed_extensions,
            )
            .is_err()
        );
        let (root_entries, _) =
            list_immediate_local_media_entries(&root, "", "", 20, &allowed_extensions).unwrap();
        assert!(root_entries.iter().all(|entry| {
            entry.name != "03 Notes.txt"
                && entry.name != "05 Linked Directory"
                && entry.name != "06 Linked.mp4"
        }));
    }

    #[test]
    fn rejects_noncanonical_paths_and_cursors() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        for invalid in [
            format!("{}/", root.display()),
            format!("{}/./child", root.display()),
            format!("{}/child//nested", root.display()),
        ] {
            assert!(
                list_immediate_directories(std::slice::from_ref(&root), &invalid, "", 100).is_err()
            );
        }
        assert!(
            list_immediate_directories(
                std::slice::from_ref(&root),
                root.to_str().unwrap(),
                "../private",
                100,
            )
            .is_err()
        );
    }

    #[cfg(unix)]
    #[test]
    fn skips_unreadable_child_directories_while_listing_accessible_siblings() {
        use std::os::unix::fs::PermissionsExt;

        // Root ignores POSIX mode 0o000 permissions.
        if unsafe { libc::geteuid() } == 0 {
            return;
        }
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let accessible = root.join("accessible");
        let unreadable = root.join("blocked");
        std::fs::create_dir(&accessible).unwrap();
        std::fs::create_dir(&unreadable).unwrap();
        std::fs::set_permissions(&unreadable, std::fs::Permissions::from_mode(0o000)).unwrap();

        let result = list_immediate_directories(
            std::slice::from_ref(&root),
            root.to_str().unwrap(),
            "",
            100,
        );
        let parent_error = list_immediate_directories(
            std::slice::from_ref(&root),
            unreadable.to_str().unwrap(),
            "",
            100,
        );
        std::fs::set_permissions(&unreadable, std::fs::Permissions::from_mode(0o755)).unwrap();

        let (children, _) = result.expect("listing parent should skip unreadable child");
        assert_eq!(
            children
                .iter()
                .map(|child| child.name.as_str())
                .collect::<Vec<_>>(),
            ["accessible"]
        );
        assert!(
            matches!(parent_error, Err(error) if error.kind() == io::ErrorKind::PermissionDenied),
            "directly opening an unreadable parent must still fail with PermissionDenied"
        );
    }
}

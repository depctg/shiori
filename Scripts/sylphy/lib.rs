// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

//! A read-only native Sylphy requester. No filesystem plugins or exports.
use serde_json::{Value, json};
use std::{
    collections::HashSet,
    ffi::{CStr, CString, c_char},
    io::{self, ErrorKind},
    panic::{AssertUnwindSafe, catch_unwind},
    rc::Rc,
    sync::{Arc, Mutex, Weak},
    thread,
    time::{Duration, Instant},
};
use syl::{
    AccessRs, Acquire, Binding, Client, Config, Interface, Namespace, RandomAccess, Scope,
    StreamEvent, Witness,
};

const READ: AccessRs = AccessRs::Live.with_witness(Witness::Any);

// Concurrent scans and downloads must share one network identity.
struct Node {
    client: Client,
    config: String,
    _state: tempfile::TempDir,
}

impl Node {
    fn connect(config: &str) -> io::Result<Arc<Self>> {
        static CURRENT: Mutex<Weak<Node>> = Mutex::new(Weak::new());
        let mut current = CURRENT
            .lock()
            .map_err(|_| io::Error::other("Sylphy unavailable"))?;
        if let Some(node) = current.upgrade() {
            if node.config == config {
                return Ok(node);
            }
            return Err(io::Error::other(
                "Wait for the current Sylphy transfer to finish.",
            ));
        }
        let settings: Value = serde_json::from_str(config)?;
        let state = tempfile::Builder::new()
            .prefix("shiori-sylphy-")
            .tempdir()?;
        let config_json = json!({
            "name": settings["name"], "key": settings["key"], "endpoint": settings["endpoint"],
            "state": state.path(), "read_only": true, "listen_from": [], "snapshot_limit": 0
        });
        let client = Config::parse(&serde_json::to_vec(&config_json)?)?.start_native()?;
        let node = Arc::new(Self {
            client,
            config: config.into(),
            _state: state,
        });
        *current = Arc::downgrade(&node);
        Ok(node)
    }
}

type Cancelled = extern "C" fn() -> bool;

// A session belongs to one synchronous Shiori source operation. Keep parent
// grants while reading their children and at most one active byte grant.
struct Session {
    active: Option<(usize, RandomAccess)>,
    files: Vec<(Rc<Namespace>, Binding)>,
    node: Arc<Node>,
    cancelled: Cancelled,
}

impl Session {
    fn check(&self) -> io::Result<()> {
        if (self.cancelled)() {
            return Err(ErrorKind::Interrupted.into());
        }
        Ok(())
    }

    fn wait(&self, peer: Option<&str>) -> io::Result<()> {
        let start = Instant::now();
        let client = &self.node.client;
        loop {
            self.check()?;
            if client
                .nodes()
                .iter()
                .any(|n| n != client.name() && peer.is_none_or(|p| p == n))
            {
                return Ok(());
            }
            if start.elapsed() > Duration::from_secs(10) {
                return Err(io::Error::new(
                    ErrorKind::TimedOut,
                    "Sylphy peer unavailable. Check the endpoint, network key, Cloudflare Access and node name.",
                ));
            }
            thread::sleep(Duration::from_millis(100));
        }
    }

    fn find(&self, name: &str) -> io::Result<Vec<Value>> {
        if name.is_empty() || name.contains('/') {
            return Err(ErrorKind::InvalidInput.into());
        }
        self.wait(None)?;
        let client = &self.node.client;
        let mut output = Vec::new();
        let pattern = if name.contains('*') {
            name.to_owned()
        } else {
            format!("*{name}*")
        };
        // One root at a time lets the built-in find run on the owning RM.
        // The client handles fallback when that peer disallows remote transforms.
        for node in client.nodes().into_iter().filter(|n| n != client.name()) {
            self.check()?;
            let stream = client.find(&pattern, &format!("/{node}"))?;
            let mut last_data = Instant::now();
            loop {
                self.check()?;
                match stream.read(65536) {
                    Ok(bytes) if bytes.is_empty() => break,
                    Ok(bytes) => {
                        output.extend(bytes);
                        last_data = Instant::now();
                    }
                    Err(e) if e.kind() == ErrorKind::WouldBlock => {
                        if let Err(error) =
                            stream.wait(StreamEvent::Readable, Duration::from_secs(1))
                            && (error.kind() != ErrorKind::TimedOut
                                || last_data.elapsed() >= Duration::from_secs(60))
                        {
                            return Err(error);
                        }
                    }
                    Err(e) => return Err(e),
                }
            }
        }
        let mut results = Vec::new();
        for path in std::str::from_utf8(&output)
            .map_err(io::Error::other)?
            .lines()
        {
            self.check()?;
            let Some((node, _)) = path.strip_prefix('/').and_then(|p| p.split_once('/')) else {
                continue;
            };
            if node == client.name() {
                continue;
            }
            let (parent, name) = client.parent(path, READ)?;
            let b = parent.inspect(Some(name))?;
            let folder = b.interface == Interface::Namespace;
            if b.access != Scope::None
                && (folder
                    || (b.interface == Interface::RandomAccess
                        && name.to_ascii_lowercase().ends_with(".zip")))
            {
                results.push(json!({"path": path, "folder": folder, "size": b.size}));
            }
        }
        Ok(results)
    }

    fn scan(&mut self, path: &str) -> io::Result<Vec<Value>> {
        let (node, _) = path
            .strip_prefix('/')
            .and_then(|p| p.split_once('/'))
            .ok_or(ErrorKind::InvalidInput)?;
        self.wait(Some(node))?;
        let (parent, name) = self.node.client.parent(path, READ)?;
        let root = parent.inspect(Some(name))?;
        let mut stack = vec![(String::new(), Rc::new(parent), root)];
        let mut visited = HashSet::new();
        let mut entries = Vec::new();
        while let Some((relative, parent, binding)) = stack.pop() {
            self.check()?;
            if binding.interface == Interface::Namespace {
                if !visited.insert(binding.id) {
                    return Err(io::Error::other("Repeated Sylphy namespace"));
                }
                let ns = Rc::new(
                    parent
                        .acquire(&binding.name, Acquire::Namespace(READ))?
                        .into_namespace()?,
                );
                if ns.describe().resource.id != binding.id {
                    return Err(ErrorKind::StaleNetworkFileHandle.into());
                }
                let prefix = if relative.is_empty() {
                    String::new()
                } else {
                    entries.push(json!({"path":relative,"folder":true,"size":0}));
                    format!("{relative}/")
                };
                for child in ns.enumerate()? {
                    stack.push((format!("{prefix}{}", child.name), ns.clone(), child));
                }
            } else if binding.interface == Interface::RandomAccess {
                entries.push(json!({"path":relative,"folder":false,"size":binding.size,"index":self.files.len()}));
                self.files.push((parent, binding));
            } else if relative.is_empty() {
                return Err(ErrorKind::Unsupported.into());
            }
        }
        Ok(entries)
    }

    fn file(&mut self, index: usize) -> io::Result<&RandomAccess> {
        self.check()?;
        if self.active.as_ref().is_none_or(|(i, _)| *i != index) {
            self.active = None;
            let (parent, binding) = self.files.get(index).ok_or(ErrorKind::InvalidInput)?;
            let file = parent
                .acquire(&binding.name, Acquire::RandomAccess(AccessRs::Live))?
                .into_rar()?;
            if file.describe().resource.id != binding.id || file.size()? != binding.size {
                return Err(io::Error::other("Sylphy source changed. Try again."));
            }
            self.active = Some((index, file));
        }
        Ok(&self.active.as_ref().unwrap().1)
    }
}

// See Sylphy.h for the lifetime and buffer contract. Errors are owned by
// Swift. No borrowed strings, Rust allocations or panics cross unaccounted.
fn call(f: impl FnOnce() -> io::Result<()>) -> *mut c_char {
    let error = match catch_unwind(AssertUnwindSafe(f)) {
        Ok(Ok(())) => return std::ptr::null_mut(),
        Ok(Err(e)) => e.to_string().replace('\0', " "),
        Err(_) => "Sylphy failed".to_owned(),
    };
    CString::new(error).unwrap().into_raw()
}

#[unsafe(no_mangle)]
unsafe extern "C" fn shiori_syl_open(
    config: *const c_char,
    cancelled: Cancelled,
    out: *mut *mut Session,
) -> *mut c_char {
    call(|| {
        let config = unsafe { CStr::from_ptr(config) }
            .to_str()
            .map_err(io::Error::other)?;
        let node = Node::connect(config)?;
        let session = Session {
            active: None,
            files: vec![],
            node,
            cancelled,
        };
        unsafe { *out = Box::into_raw(Box::new(session)) };
        Ok(())
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn shiori_syl_list(
    session: *mut Session,
    query: *const c_char,
    find: bool,
    out: *mut *mut c_char,
) -> *mut c_char {
    call(|| {
        let s = unsafe { &mut *session };
        let query = unsafe { CStr::from_ptr(query) }
            .to_str()
            .map_err(io::Error::other)?;
        let entries = if find { s.find(query)? } else { s.scan(query)? };
        unsafe { *out = CString::new(serde_json::to_vec(&entries)?)?.into_raw() };
        Ok(())
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn shiori_syl_read(
    session: *mut Session,
    index: usize,
    offset: u64,
    count: usize,
    out: *mut u8,
) -> *mut c_char {
    call(|| {
        let file = unsafe { &mut *session }.file(index)?;
        let mut done = 0;
        while done < count {
            let bytes = file.read(offset + done as u64, (count - done).min(syl::MAX_IO))?;
            if bytes.is_empty() || bytes.len() > count - done {
                return Err(ErrorKind::UnexpectedEof.into());
            }
            unsafe {
                out.add(done)
                    .copy_from_nonoverlapping(bytes.as_ptr(), bytes.len())
            };
            done += bytes.len();
        }
        Ok(())
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn shiori_syl_checksum(
    session: *mut Session,
    index: usize,
    out: *mut u8,
) -> *mut c_char {
    call(|| {
        let s = unsafe { &mut *session };
        let size = s.files.get(index).ok_or(ErrorKind::InvalidInput)?.1.size;
        let digest = s.file(index)?.checksum(0, size)?;
        unsafe { out.copy_from_nonoverlapping(digest.as_ptr(), digest.len()) };
        Ok(())
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn shiori_syl_free(value: *mut c_char) {
    drop(unsafe { CString::from_raw(value) });
}

#[unsafe(no_mangle)]
unsafe extern "C" fn shiori_syl_close(session: *mut Session) {
    drop(unsafe { Box::from_raw(session) });
}

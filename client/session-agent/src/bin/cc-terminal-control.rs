//! Private session supervisor and control client. Data bypasses this process.
#![cfg(unix)]
use cc_terminal_agent_pilot::control;
use serde_json::Value;
use std::io;
use std::path::Path;

#[cfg(target_os = "linux")]
mod manager {
    use super::*;
    use serde_json::json;
    use std::collections::BTreeMap;
    use std::fs::{self, File, OpenOptions, Permissions};
    use std::io::{Read, Write};
    use std::os::fd::AsRawFd;
    use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt};
    use std::os::unix::net::UnixListener;
    use std::path::PathBuf;
    use std::process::{Child, Command, Stdio};
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::time::{Duration, Instant};
    static STOP: AtomicBool = AtomicBool::new(false);
    extern "C" fn stop(_: libc::c_int) { STOP.store(true, Ordering::Relaxed); }

    struct Session {
        child: Child,
        socket: PathBuf,
        command: Vec<String>,
        mode: String,
    }
    struct Manager {
        root: PathBuf,
        daemon: PathBuf,
        sessions: BTreeMap<String, Session>,
    }
    fn error(message: &str) -> io::Error { io::Error::other(message) }
    fn id(params: &Value) -> io::Result<&str> {
        let value = params["session"].as_str().ok_or_else(|| error("session id is required"))?;
        if value.is_empty() || value.len() > 48 || !value.bytes().all(|c| c.is_ascii_alphanumeric() || c==b'-' || c==b'_') {
            return Err(error("session id must be 1..48 ASCII letters, digits, '-' or '_'"));
        }
        Ok(value)
    }
    fn private_file(path: &Path) -> io::Result<File> {
        let file = OpenOptions::new().read(true).append(true).create(true).mode(0o600)
            .custom_flags(libc::O_NOFOLLOW|libc::O_CLOEXEC).open(path)?;
        let meta = file.metadata()?;
        if !meta.is_file() || meta.uid()!=unsafe{libc::geteuid()} || meta.nlink()!=1 || meta.mode()&0o077!=0 {
            return Err(error("manager file must be private, regular, owned and single-link"));
        }
        Ok(file)
    }
    fn describe(name: &str, session: &mut Session) -> io::Result<Value> {
        let exit = session.child.try_wait()?;
        Ok(json!({"session":name,"daemon_pid":session.child.id(),"running":exit.is_none(),
            "exit_status":exit.map(|v|v.to_string()),"socket":session.socket,
            "mode":session.mode,"command":session.command}))
    }
    fn close(session: &mut Session) -> io::Result<()> {
        if session.child.try_wait()?.is_some() { return Ok(()); }
        // Child is still owned/unreaped, so its PID cannot have been reused.
        if unsafe{libc::kill(session.child.id() as i32,libc::SIGTERM)}!=0 {
            return Err(io::Error::last_os_error());
        }
        let deadline=Instant::now()+Duration::from_secs(8);
        while session.child.try_wait()?.is_none() {
            if Instant::now()>=deadline { return Err(error("session did not stop; retained for inspection")); }
            std::thread::sleep(Duration::from_millis(20));
        }
        Ok(())
    }
    impl Manager {
        fn create(&mut self, params: &Value) -> io::Result<Value> {
            let name=id(params)?.to_owned();
            if self.sessions.contains_key(&name) { return Err(error("session id is already registered")); }
            if self.sessions.len()>=16 { return Err(error("manager session limit reached (16)")); }
            let command:Vec<String>=serde_json::from_value(params["command"].clone())?;
            if command.is_empty() || command.len()>256 || command[0].is_empty() || command.iter().any(|v|v.contains('\0')) {
                return Err(error("command must be a non-empty argv array, at most 256 items"));
            }
            let mode=params.get("mode").and_then(Value::as_str).unwrap_or("disk");
            if !matches!(mode,"disk"|"vt"|"raw") { return Err(error("mode must be disk, vt or raw")); }
            let capacity=params.get("ring_bytes").and_then(Value::as_u64).unwrap_or(8*1024*1024);
            if !(1024..=64*1024*1024).contains(&capacity) { return Err(error("ring_bytes out of bounds")); }
            let directory=self.root.join(&name);
            let resume=params.get("resume").and_then(Value::as_bool).unwrap_or(false);
            if directory.exists() {
                if !resume || mode!="disk" { return Err(error("existing directory requires explicit disk resume")); }
                let meta=fs::symlink_metadata(&directory)?;
                if !meta.is_dir() || meta.uid()!=unsafe{libc::geteuid()} || meta.mode()&0o077!=0 {
                    return Err(error("invalid session directory"));
                }
            } else {
                if resume { return Err(error("resume requires an existing session directory")); }
                fs::DirBuilder::new().mode(0o700).create(&directory)?;
            }
            let socket=directory.join("data.sock");
            if socket.as_os_str().len()>100 { return Err(error("session socket path is too long")); }
            let log=private_file(&directory.join("daemon.log"))?;
            let mut invocation=Command::new(&self.daemon);
            invocation.arg("serve").arg(&socket).arg(capacity.to_string());
            match mode { "vt"=>{invocation.arg("--volatile");}, "raw"=>{invocation.arg("--raw");}, _=>{} }
            invocation.arg("--").args(&command).stdin(Stdio::null())
                .stdout(Stdio::from(log.try_clone()?)).stderr(Stdio::from(log));
            invocation.current_dir(&directory);
            if let Some(cwd)=params.get("cwd").and_then(Value::as_str) { invocation.current_dir(cwd); }
            let mut session=Session{child:invocation.spawn()?,socket,command,mode:mode.to_owned()};
            let deadline=Instant::now()+Duration::from_secs(8);
            loop {
                if session.child.try_wait()?.is_some() {
                    return Err(error("session daemon exited during startup; inspect its private daemon.log"));
                }
                if session.socket.exists() && control::call_timeout(&session.socket,"protocol.info",Value::Null,Duration::from_millis(250)).is_ok() { break; }
                if Instant::now()>=deadline {
                    // Retain even failed-start sessions if shutdown could not finish.
                    let stopped=close(&mut session);
                    if stopped.is_err() { self.sessions.insert(name,session); }
                    return Err(error("session startup deadline exceeded; inspect daemon.log"));
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            let description=describe(&name,&mut session)?;
            self.sessions.insert(name,session);
            Ok(description)
        }
        fn handle(&mut self, request:&control::Request) -> io::Result<Value> {
            match request.method.as_str() {
                "protocol.info"=>Ok(json!({"control":"CCC2/1","data_bypasses_manager":true,"multi_viewer":true,
                    "methods":["session.create","session.list","session.get","session.attach",
                        "session.detach","session.close","session.snapshot","session.checkpoint","diagnostics.get"]})),
                "session.create"=>self.create(&request.params),
                "session.list"=>self.sessions.iter_mut().map(|(name,s)|describe(name,s)).collect::<io::Result<Vec<_>>>().map(Value::from),
                method=>{
                    if !matches!(method,"session.get"|"session.attach"|"session.detach"|"session.close"|
                        "session.snapshot"|"session.checkpoint"|"diagnostics.get") {
                        return Err(io::Error::new(io::ErrorKind::Unsupported,"unknown manager method"));
                    }
                    let name=id(&request.params)?;
                    let session=self.sessions.get_mut(name).ok_or_else(||error("unknown session"))?;
                    if method=="session.close" {
                        close(session)?;
                        let description=describe(name,session)?;
                        self.sessions.remove(name);
                        return Ok(description);
                    }
                    if method=="session.attach" {
                        if session.child.try_wait()?.is_some() { return Err(error("session daemon exited")); }
                        return Ok(json!({"socket":session.socket,"data_protocol":"CCP2","fresh_offset":u64::MAX,
                            "ownership":"shared by data connections under the session owner"}));
                    }
                    let state=control::call(&session.socket,method,Value::Null)?;
                    Ok(json!({"session":name,"state":state}))
                }
            }
        }
    }
    pub fn serve(root:&Path,daemon:&Path) -> io::Result<()> {
        let meta=fs::symlink_metadata(root)?;
        if !meta.is_dir() || meta.uid()!=unsafe{libc::geteuid()} || meta.mode()&0o077!=0 {
            return Err(error("manager root must already be owned and mode 0700"));
        }
        let root=root.canonicalize()?;
        let daemon=daemon.canonicalize()?;
        let lock=private_file(&root.join("manager.lock"))?;
        if unsafe{libc::flock(lock.as_raw_fd(),libc::LOCK_EX|libc::LOCK_NB)}!=0 { return Err(error("another manager owns root")); }
        let socket=root.join("manager.sock");
        if socket.exists() {
            use std::os::unix::fs::FileTypeExt;
            let meta=fs::symlink_metadata(&socket)?;
            if !meta.file_type().is_socket() || meta.uid()!=unsafe{libc::geteuid()} { return Err(error("refusing non-owned stale socket")); }
            fs::remove_file(&socket)?;
        }
        let listener=UnixListener::bind(&socket)?;
        fs::set_permissions(&socket,Permissions::from_mode(0o600))?;
        listener.set_nonblocking(true)?;
        unsafe{libc::signal(libc::SIGTERM,stop as *const () as libc::sighandler_t);
            libc::signal(libc::SIGINT,stop as *const () as libc::sighandler_t);}
        let mut manager=Manager{root,daemon,sessions:BTreeMap::new()};
        println!("READY {}",socket.display());io::stdout().flush()?;
        let result=(|| {
            while !STOP.load(Ordering::Relaxed) {
                match listener.accept() {
                    Ok((mut stream,_))=>{
                        stream.set_read_timeout(Some(Duration::from_secs(3)))?;
                        let mut hello=[0;12];
                        let outcome=stream.read_exact(&mut hello).and_then(|_|control::serve_after_hello(&mut stream,hello,|r|manager.handle(r)));
                        if let Err(e)=outcome { eprintln!("manager_control_error kind={:?} message={e}",e.kind()); }
                    }
                    Err(e) if e.kind()==io::ErrorKind::WouldBlock=>std::thread::sleep(Duration::from_millis(10)),
                    Err(e)=>return Err(e),
                }
            }
            Ok(())
        })();
        let mut cleanup=None;
        for session in manager.sessions.values_mut() {
            if let Err(error)=close(session) { cleanup=Some(error); }
        }
        fs::remove_file(socket)?;
        result.and(cleanup.map_or(Ok(()),Err))
    }
}

fn main()->io::Result<()> {
    let args:Vec<String>=std::env::args().skip(1).collect();
    if args.first().map(String::as_str)==Some("call") && (3..=4).contains(&args.len()) {
        let params=if let Some(value)=args.get(3){serde_json::from_str(value)?}else{Value::Null};
        let result=control::call(Path::new(&args[1]),&args[2],params)?;
        println!("{}",serde_json::to_string_pretty(&result)?);
        return Ok(());
    }
    #[cfg(target_os="linux")]
    if args.len()==4 && args[0]=="serve" && args[2]=="--daemon" {
        return manager::serve(Path::new(&args[1]),Path::new(&args[3]));
    }
    Err(io::Error::other("Usage: cc-terminal-control call SOCKET METHOD [JSON] | serve PRIVATE_ROOT --daemon DAEMON"))
}

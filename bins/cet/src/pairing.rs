use super::read_bounded;
use anyhow::{Result, ensure};
#[cfg(not(unix))]
use cap_std::ambient_authority;
use cap_std::fs::Dir;
#[cfg(unix)]
use cap_std::fs::MetadataExt;
use cet_api::PairRequest;
use serde_json::json;
use std::{
    fs,
    io::{Read, Write},
    path::{Path, PathBuf},
};

const TOKEN_FILE: &str = "worker.token";

fn private_metadata(dir: &Dir, name: &str) -> Result<Option<cap_std::fs::Metadata>> {
    let meta = match dir.symlink_metadata(name) {
        Ok(meta) => meta,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error.into()),
    };
    ensure!(
        meta.is_file() && !meta.file_type().is_symlink(),
        "pairing files must be regular files, not symlinks: {name}"
    );
    #[cfg(unix)]
    {
        use cap_std::fs::PermissionsExt;
        ensure!(
            meta.permissions().mode() & 0o077 == 0 && meta.nlink() == 1,
            "pairing files must be private and not hard-linked: {name}"
        );
    }
    Ok(Some(meta))
}

fn read_private(dir: &Dir, name: &str, limit: usize) -> Result<Option<String>> {
    let Some(before) = private_metadata(dir, name)? else {
        return Ok(None);
    };
    let mut options = cap_std::fs::OpenOptions::new();
    options.read(true);
    #[cfg(unix)]
    {
        use cap_std::fs::OpenOptionsExt;
        options.custom_flags(libc::O_CLOEXEC | libc::O_NOFOLLOW);
    }
    let file = dir.open_with(name, &options)?;
    let opened = file.metadata()?;
    let after =
        private_metadata(dir, name)?.ok_or_else(|| anyhow::anyhow!("pairing file disappeared"))?;
    ensure!(opened.is_file(), "pairing file changed while opening");
    #[cfg(unix)]
    {
        ensure!(
            opened.mode() & 0o077 == 0 && opened.nlink() == 1,
            "pairing files must be private and not hard-linked: {name}"
        );
        ensure!(
            before.dev() == opened.dev()
                && before.ino() == opened.ino()
                && after.dev() == opened.dev()
                && after.ino() == opened.ino(),
            "pairing file changed while opening"
        );
    }
    #[cfg(not(unix))]
    let _ = (before, after);
    let mut text = String::new();
    file.take((limit + 1) as u64).read_to_string(&mut text)?;
    ensure!(text.len() <= limit, "pairing file too large");
    Ok(Some(text))
}

fn private_file(dir: &Dir, name: &str, text: &str) -> Result<()> {
    let mut options = cap_std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use cap_std::fs::OpenOptionsExt;
        options
            .mode(0o600)
            .custom_flags(libc::O_CLOEXEC | libc::O_NOFOLLOW);
    }
    let mut file = dir.open_with(name, &options)?;
    file.write_all(text.as_bytes())?;
    file.sync_all()?;
    Ok(())
}

fn check_config(dir: &Dir, name: &str, value: &serde_json::Value) -> Result<bool> {
    if let Some(text) = read_private(dir, name, 65536)? {
        ensure!(
            serde_json::from_str::<serde_json::Value>(&text)? == *value,
            "existing connection config differs; retain saved credential and review config"
        );
        Ok(true)
    } else {
        Ok(false)
    }
}

fn sync_directory(#[cfg_attr(not(unix), allow(unused_variables))] dir: &Dir) -> Result<()> {
    #[cfg(unix)]
    // cap-std directory handles are O_PATH on Linux, which fsync rejects (EBADF).
    dir.open(".")?.sync_all()?;
    Ok(())
}

fn remove_private(dir: &Dir, name: &str) -> Result<()> {
    match dir.remove_file(name) {
        Ok(()) => Ok(()),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(error.into()),
    }
}

fn cleanup_created(dir: &Dir, state_created: bool, token_created: bool) -> Result<()> {
    let mut first_error: Option<anyhow::Error> = None;
    if state_created && let Err(error) = remove_private(dir, "pair-state.json") {
        first_error = Some(error);
    }
    if token_created
        && let Err(error) = remove_private(dir, TOKEN_FILE)
        && first_error.is_none()
    {
        first_error = Some(error);
    }
    if let Err(error) = sync_directory(dir)
        && first_error.is_none()
    {
        first_error = Some(error);
    }
    first_error.map_or(Ok(()), Err)
}

/// Open the output directory once and keep the descriptor for every sensitive
/// read/write. The display path is lexical and is used only for values written
/// into the generated connection config; file contents are always accessed
/// relative to the pinned directory descriptor.
fn open_output_dir(path: &Path) -> Result<(PathBuf, Dir)> {
    if !path.try_exists()? {
        #[cfg_attr(not(unix), allow(unused_mut))]
        let mut builder = fs::DirBuilder::new();
        #[cfg(unix)]
        {
            use std::os::unix::fs::DirBuilderExt;
            builder.mode(0o700);
        }
        builder.create(path)?;
    }
    let meta = fs::symlink_metadata(path)?;
    ensure!(
        meta.is_dir() && !meta.file_type().is_symlink(),
        "pair output must be a private directory"
    );
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        ensure!(
            meta.permissions().mode() & 0o077 == 0,
            "pair output permissions must be 0700"
        );
    }

    #[cfg(unix)]
    let file = {
        use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
        let mut options = fs::OpenOptions::new();
        options
            .read(true)
            .custom_flags(libc::O_CLOEXEC | libc::O_DIRECTORY | libc::O_NOFOLLOW);
        let file = options
            .open(path)
            .map_err(|error| anyhow::anyhow!("pair output must be a private directory: {error}"))?;
        let opened = file.metadata()?;
        ensure!(
            opened.is_dir() && meta.dev() == opened.dev() && meta.ino() == opened.ino(),
            "pair output changed while opening"
        );
        file
    };
    #[cfg(unix)]
    let dir = Dir::from_std_file(file);
    #[cfg(not(unix))]
    let dir = Dir::open_ambient_dir(path, ambient_authority())?;
    let opened = dir.dir_metadata()?;
    ensure!(
        opened.is_dir() && !opened.file_type().is_symlink(),
        "pair output must be a private directory"
    );
    #[cfg(unix)]
    {
        ensure!(
            opened.mode() & 0o077 == 0,
            "pair output permissions must be 0700"
        );
    }
    let display = if path.is_absolute() {
        path.to_path_buf()
    } else {
        std::env::current_dir()?.join(path)
    };
    Ok((display, dir))
}

/// 用一次性短码兑换授权：客户端只需服务器公共地址、自己的私钥与输出目录。
/// 服务器端按短码摘要定位邀请、校验设备绑定并即时消费短码。
/// Where the target node comes from. A bare public key relies on LAN discovery.
pub enum PeerSource<'a> {
    File(&'a Path),
    Id(&'a str),
}

pub fn pair_with_code(
    code: &str,
    peer: PeerSource<'_>,
    key: &Path,
    output: &Path,
    relay: Option<&str>,
    lan: bool,
) -> Result<()> {
    let normalized: String = code
        .chars()
        .filter(|c| *c != '-' && !c.is_whitespace())
        .flat_map(char::to_uppercase)
        .collect();
    ensure!(normalized.len() == 8, "short code must be 8 characters");
    let server: cet_net::EndpointAddr = match peer {
        PeerSource::File(path) => serde_json::from_str(&read_bounded(path, 65536)?)?,
        PeerSource::Id(id) => cet_net::EndpointAddr::new(id.trim().parse()?),
    };

    let key = std::fs::canonicalize(key)?;
    let secret: cet_net::SecretKey = read_bounded(&key, 128)?.trim().parse()?;
    let peer_id = secret.public().to_string();

    let (output, output_dir) = open_output_dir(output)?;
    let identity = json!({"version":1,"mode":"code","server_id":server.id,"peer_id":peer_id});
    let state_exists = if let Some(text) = read_private(&output_dir, "pair-state.json", 4096)? {
        ensure!(
            serde_json::from_str::<serde_json::Value>(&text)? == identity,
            "output belongs to a different pairing"
        );
        true
    } else {
        let mut entries = output_dir.entries()?;
        ensure!(
            entries.next().transpose()?.is_none(),
            "pair output must be empty on first use"
        );
        false
    };

    let token_path = output.join("worker.token");
    let peer_path = output.join("host-address.json");
    let config_path = output.join("connections.json");
    let mut connection = json!({"label":"已配对节点","transport":"quic",
        "executable":std::env::current_exe()?, "peer_file":peer_path,
        "mesh_key":key,"token_file":token_path});
    if let Some(relay) = relay {
        connection["relay"] = json!(relay);
    }
    if lan {
        connection["lan"] = json!(true);
    }
    let configs = [
        ("host-address.json", serde_json::to_value(&server)?),
        (
            "connections.json",
            json!({"version":1,"connections":[connection]}),
        ),
    ];
    let mut has_config = false;
    for (name, value) in &configs {
        has_config |= check_config(&output_dir, name, value)?;
    }
    let saved_token = read_private(&output_dir, TOKEN_FILE, 128)?;
    let token_exists = saved_token.is_some();
    let token = if let Some(token) = saved_token {
        token.trim().to_owned()
    } else {
        ensure!(
            !has_config,
            "saved pairing credential is missing; restore it before retrying"
        );
        cet_auth::secret()?
    };
    ensure!(
        token.len() == 64 && token.bytes().all(|b| b.is_ascii_hexdigit()),
        "invalid saved token"
    );

    let state_created = !state_exists;
    if state_created {
        private_file(
            &output_dir,
            "pair-state.json",
            &serde_json::to_string_pretty(&identity)?,
        )?;
    }
    let token_created = !token_exists;
    if token_created && let Err(error) = private_file(&output_dir, TOKEN_FILE, &token) {
        if let Err(cleanup_error) = cleanup_created(&output_dir, state_created, false) {
            anyhow::bail!(
                "could not save pairing credential: {error}; local cleanup failed: {cleanup_error}"
            );
        }
        return Err(error);
    }
    sync_directory(&output_dir)?;

    let runtime = tokio::runtime::Runtime::new()?;
    let discovery = if lan {
        cet_net::LanDiscovery::Resolve
    } else {
        cet_net::LanDiscovery::Off
    };
    let endpoint = runtime.block_on(cet_net::bind_mesh_with(secret, relay, discovery))?;
    let response = runtime.block_on(cet_net::pair_call(
        &endpoint,
        server.clone(),
        &PairRequest {
            invitation_id: String::new(),
            secret: String::new(),
            token,
            short_code: Some(normalized),
        },
    ));
    runtime.block_on(endpoint.close());
    let response = response?;
    if !response.ok {
        if let Err(error) = cleanup_created(&output_dir, state_created, token_created) {
            anyhow::bail!(
                "pairing denied; short code invalid, expired or already used; local cleanup failed: {error}"
            );
        }
        anyhow::bail!("pairing denied; short code invalid, expired or already used");
    }

    for (name, value) in &configs {
        if !check_config(&output_dir, name, value)? {
            private_file(&output_dir, name, &serde_json::to_string_pretty(value)?)?;
        }
    }
    sync_directory(&output_dir)?;
    println!(
        "{}",
        serde_json::to_string_pretty(&json!({"ok":true,"data":response.data,
        "connections_file":config_path,"token_file":token_path}))?
    );
    Ok(())
}

pub fn pair(
    invitation: &Path,
    key: &Path,
    output: &Path,
    relay: Option<&str>,
    lan: bool,
) -> Result<()> {
    let ticket: cet_net::PairTicket = serde_json::from_str(&read_bounded(invitation, 65536)?)?;
    ensure!(ticket.version == 1, "unsupported invitation version");
    ensure!(
        !ticket.invitation.id.is_empty()
            && ticket.invitation.id.len() <= 64
            && ticket.invitation.secret.len() == 64
            && ticket
                .invitation
                .secret
                .bytes()
                .all(|b| b.is_ascii_hexdigit()),
        "invalid invitation"
    );
    let key = std::fs::canonicalize(key)?;
    let secret: cet_net::SecretKey = read_bounded(&key, 128)?.trim().parse()?;
    ensure!(
        secret.public().to_string() == ticket.invitation.peer_id,
        "invitation is bound to a different device key"
    );
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)?
        .as_millis() as i64;
    ensure!(ticket.invitation.expires_at_ms > now, "invitation expired");

    let (output, output_dir) = open_output_dir(output)?;
    let identity = json!({"version":1,"invitation_id":ticket.invitation.id,"server_id":ticket.server.id,"peer_id":ticket.invitation.peer_id});
    let state_exists = if let Some(text) = read_private(&output_dir, "pair-state.json", 4096)? {
        ensure!(
            serde_json::from_str::<serde_json::Value>(&text)? == identity,
            "output belongs to a different pairing"
        );
        true
    } else {
        let mut entries = output_dir.entries()?;
        ensure!(
            entries.next().transpose()?.is_none(),
            "pair output must be empty on first use"
        );
        false
    };

    let token_path = output.join("worker.token");
    let peer_path = output.join("host-address.json");
    let config_path = output.join("connections.json");
    let mut connection = json!({"label":"已配对节点","transport":"quic",
        "executable":std::env::current_exe()? ,"peer_file":peer_path,
        "mesh_key":key,"token_file":token_path});
    if let Some(relay) = relay {
        connection["relay"] = json!(relay);
    }
    if lan {
        connection["lan"] = json!(true);
    }
    let configs = [
        ("host-address.json", serde_json::to_value(&ticket.server)?),
        (
            "connections.json",
            json!({"version":1,"connections":[connection]}),
        ),
    ];
    let mut has_config = false;
    for (name, value) in &configs {
        has_config |= check_config(&output_dir, name, value)?;
    }
    let saved_token = read_private(&output_dir, TOKEN_FILE, 128)?;
    let token_exists = saved_token.is_some();
    let token = if let Some(token) = saved_token {
        token.trim().to_owned()
    } else {
        ensure!(
            !has_config,
            "saved pairing credential is missing; restore it before retrying"
        );
        cet_auth::secret()?
    };
    ensure!(
        token.len() == 64 && token.bytes().all(|b| b.is_ascii_hexdigit()),
        "invalid saved token"
    );

    let state_created = !state_exists;
    if state_created {
        private_file(
            &output_dir,
            "pair-state.json",
            &serde_json::to_string_pretty(&identity)?,
        )?;
    }
    let token_created = !token_exists;
    if token_created && let Err(error) = private_file(&output_dir, TOKEN_FILE, &token) {
        if let Err(cleanup_error) = cleanup_created(&output_dir, state_created, false) {
            anyhow::bail!(
                "could not save pairing credential: {error}; local cleanup failed: {cleanup_error}"
            );
        }
        return Err(error);
    }
    sync_directory(&output_dir)?;

    let runtime = tokio::runtime::Runtime::new()?;
    let discovery = if lan {
        cet_net::LanDiscovery::Resolve
    } else {
        cet_net::LanDiscovery::Off
    };
    let endpoint = runtime.block_on(cet_net::bind_mesh_with(secret, relay, discovery))?;
    let response = runtime.block_on(cet_net::pair_call(
        &endpoint,
        ticket.server.clone(),
        &PairRequest {
            invitation_id: ticket.invitation.id,
            secret: ticket.invitation.secret,
            token,
            short_code: None,
        },
    ));
    runtime.block_on(endpoint.close());
    let response = response?;
    if !response.ok {
        if let Err(error) = cleanup_created(&output_dir, state_created, token_created) {
            anyhow::bail!(
                "pairing denied; invitation or authorization is no longer valid; local cleanup failed: {error}"
            );
        }
        anyhow::bail!("pairing denied; invitation or authorization is no longer valid");
    }

    for (name, value) in configs {
        if !check_config(&output_dir, name, &value)? {
            private_file(&output_dir, name, &serde_json::to_string_pretty(&value)?)?;
        }
    }
    sync_directory(&output_dir)?;
    println!(
        "{}",
        serde_json::to_string_pretty(&json!({"ok":true,"data":response.data,
        "connections_file":config_path,"token_file":token_path}))?
    );
    Ok(())
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn output_descriptor_stays_bound_after_path_replacement() -> Result<()> {
        let root = std::env::temp_dir().join(format!(
            "cet-pairing-dir-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)?
                .as_nanos()
        ));
        fs::create_dir(&root)?;
        let result: Result<()> = (|| {
            let output = root.join("output");
            fs::create_dir(&output)?;
            fs::set_permissions(&output, fs::Permissions::from_mode(0o700))?;
            let (_, dir) = open_output_dir(&output)?;

            let moved = root.join("moved");
            fs::rename(&output, &moved)?;
            fs::create_dir(&output)?;
            fs::set_permissions(&output, fs::Permissions::from_mode(0o700))?;
            private_file(&dir, TOKEN_FILE, "bound-to-open-directory")?;
            assert_eq!(
                fs::read_to_string(moved.join(TOKEN_FILE))?,
                "bound-to-open-directory"
            );
            assert!(!output.join(TOKEN_FILE).exists());
            drop(dir);
            Ok(())
        })();
        let cleanup = fs::remove_dir_all(&root);
        result?;
        cleanup?;
        Ok(())
    }
}

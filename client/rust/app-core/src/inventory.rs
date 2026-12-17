//! Inventory CRUD over the unlocked vault: hosts, groups, jump profiles,
//! proxies, tunnels, snippets, notes, known hosts, vault settings and AI
//! provider configs. Identical in Local and Synced profiles (the writer
//! picks local revisions or the outbox). Validation: cc-models validators
//! plus referential checks against the working set.

use crate::app::AppCore;
use crate::dto::*;
use crate::error::{AppError, AppResult};
use crate::session::Unlocked;
use crate::working_set::WorkingSet;
use cc_models::host::Host;
use cc_models::known_host::KnownHostSource;
use cc_models::secret::{Secret, SecretKind, SecretValue};
use cc_models::{ObjectId, ObjectKind, VaultObject};
use std::collections::HashSet;

fn exists(ws: &WorkingSet, id: ObjectId, kind: ObjectKind, field: &str) -> AppResult<()> {
    match ws.kind_of(id) {
        Some(k) if k == kind => Ok(()),
        _ => Err(AppError::invalid(
            field.to_owned(),
            format!("references a missing {kind:?} ({id})"),
        )),
    }
}

/// Referential integrity of an object about to be saved.
pub(crate) fn validate_refs(ws: &WorkingSet, obj: &VaultObject) -> AppResult<()> {
    match obj {
        VaultObject::DbConnection(connection) => {
            use cc_models::database::DbRoute;
            connection.validate()?;
            match &connection.route {
                DbRoute::Direct => {}
                DbRoute::Ssh { host_id } => exists(ws, *host_id, ObjectKind::Host, "route")?,
                DbRoute::Jump { jump_profile_id } => {
                    exists(ws, *jump_profile_id, ObjectKind::JumpProfile, "route")?
                }
                DbRoute::Proxy { proxy_id } => exists(ws, *proxy_id, ObjectKind::Proxy, "route")?,
                DbRoute::Kubernetes { context_id, .. } => {
                    exists(ws, *context_id, ObjectKind::KubeContext, "route")?
                }
                DbRoute::Tunnel { tunnel_id } => match ws.tunnel(*tunnel_id) {
                    Some(tunnel) if tunnel.kind == cc_models::tunnel::TunnelKind::Local => {}
                    Some(_) => {
                        return Err(AppError::invalid("route", "tunnel must be a local forward"))
                    }
                    None => exists(ws, *tunnel_id, ObjectKind::Tunnel, "route")?,
                },
                DbRoute::Docker { host_id, .. } => {
                    if let Some(id) = host_id {
                        exists(ws, *id, ObjectKind::Host, "route")?
                    }
                }
            }
            if let Some(id) = connection.group_id {
                exists(ws, id, ObjectKind::Group, "group_id")?;
            }
            for id in connection.auth.secret_ids() {
                exists(ws, id, ObjectKind::Secret, "auth")?;
            }
        }
        VaultObject::KubeCluster(cluster) => {
            use cc_models::kubernetes::KubeRoute;
            cluster.validate()?;
            match &cluster.route {
                KubeRoute::Direct => {}
                KubeRoute::Ssh { host_id } => exists(ws, *host_id, ObjectKind::Host, "route")?,
                KubeRoute::Jump { jump_profile_id } => {
                    exists(ws, *jump_profile_id, ObjectKind::JumpProfile, "route")?
                }
                KubeRoute::Proxy { proxy_id } => exists(ws, *proxy_id, ObjectKind::Proxy, "route")?,
            }
            for context in ws
                .kube_contexts()
                .iter()
                .filter(|c| c.cluster_id == cluster.id)
            {
                context.validate_cluster(cluster)?;
            }
        }
        VaultObject::KubeContext(context) => {
            let cluster = ws
                .kube_cluster(context.cluster_id)
                .ok_or_else(|| AppError::invalid("cluster_id", "cluster is unavailable"))?;
            context.validate_cluster(&cluster)?;
            for id in context.auth.secret_ids() {
                exists(ws, id, ObjectKind::Secret, "auth")?;
            }
        }
        VaultObject::RdpHost(h) => {
            h.validate()?;
            if let Some(g) = h.group_id {
                exists(ws, g, ObjectKind::Group, "group_id")?;
            }
            if let Some(c) = h.credential_id {
                if !ws
                    .credential(c)
                    .is_some_and(|c| c.kind == cc_models::credential::CredentialKind::Password && c.storage.is_none())
                {
                    return Err(AppError::invalid(
                        "credential_id",
                        "RDP requires a password credential",
                    ));
                }
            }
        }
        VaultObject::Host(h) => {
            if let Some(c) = h.credential_id {
                exists(ws, c, ObjectKind::Credential, "credential_id")?;
                if ws.credential(c).is_some_and(|c| c.storage.is_some()) {
                    return Err(AppError::invalid("credential_id", "credential is bound to storage"));
                }
            }
            if let Some(g) = h.group_id {
                exists(ws, g, ObjectKind::Group, "group_id")?;
            }
            if let Some(p) = h.jump_profile_id {
                exists(ws, p, ObjectKind::JumpProfile, "jump_profile_id")?;
            }
            if let Some(p) = h.proxy_id {
                exists(ws, p, ObjectKind::Proxy, "proxy_id")?;
            }
            let mut seen = HashSet::new();
            for hop in &h.jump_chain {
                if !seen.insert(*hop) {
                    return Err(AppError::invalid("jump_chain", "a host appears twice"));
                }
                exists(ws, *hop, ObjectKind::Host, "jump_chain")?;
            }
        }
        VaultObject::Group(g) => {
            if let Some(c) = g.inherited_credential_id {
                exists(ws, c, ObjectKind::Credential, "inherited_credential_id")?;
                if ws.credential(c).is_some_and(|c| c.storage.is_some()) {
                    return Err(AppError::invalid("inherited_credential_id", "credential is bound to storage"));
                }
            }
            if let Some(p) = g.inherited_jump_profile_id {
                exists(ws, p, ObjectKind::JumpProfile, "inherited_jump_profile_id")?;
            }
            // Parent chain must exist and must not loop back to this group.
            let mut cur = g.parent_id;
            let mut depth = 0;
            while let Some(pid) = cur {
                if pid == g.id {
                    return Err(AppError::invalid("parent_id", "group parents form a cycle"));
                }
                depth += 1;
                if depth > cc_ssh_core::planner::MAX_GROUP_DEPTH {
                    return Err(AppError::invalid("parent_id", "group nesting too deep"));
                }
                let parent = ws
                    .group(pid)
                    .ok_or_else(|| AppError::invalid("parent_id", "references a missing group"))?;
                cur = parent.parent_id;
            }
        }
        VaultObject::JumpProfile(p) => {
            let mut seen = HashSet::new();
            for hop in &p.chain {
                if !seen.insert(*hop) {
                    return Err(AppError::invalid("chain", "a host appears twice"));
                }
                exists(ws, *hop, ObjectKind::Host, "chain")?;
            }
        }
        VaultObject::Tunnel(t) => exists(ws, t.host_id, ObjectKind::Host, "host_id")?,
        VaultObject::Credential(c) => {
            if let Some(s) = c.secret_id {
                let ok = matches!(
                    ws.secret_kind(s),
                    Some(SecretKind::Password | SecretKind::SshPrivateKey)
                );
                if !ok {
                    return Err(AppError::invalid(
                        "secret_id",
                        "references a missing secret",
                    ));
                }
            }
            if let Some(s) = c.passphrase_secret_id {
                if ws.secret_kind(s) != Some(SecretKind::SshKeyPassphrase) {
                    return Err(AppError::invalid(
                        "passphrase_secret_id",
                        "references a missing secret",
                    ));
                }
            }
        }
        _ => {}
    }
    Ok(())
}

/// Names of objects that reference `id` (blocking deletion).
fn referrers(ws: &WorkingSet, id: ObjectId) -> Vec<String> {
    let mut out = Vec::new();
    for o in ws.objects() {
        let hit = match &o {
            VaultObject::DbConnection(c) => {
                c.route.reference() == Some(id)
                    || c.group_id == Some(id)
                    || c.auth.secret_ids().contains(&id)
            }
            VaultObject::KubeCluster(c) => c.route.reference() == Some(id),
            VaultObject::KubeContext(c) => c.cluster_id == id || c.auth.secret_ids().contains(&id),
            VaultObject::RdpHost(h) => h.credential_id == Some(id) || h.group_id == Some(id),
            VaultObject::Host(h) => {
                h.credential_id == Some(id)
                    || h.group_id == Some(id)
                    || h.jump_profile_id == Some(id)
                    || h.proxy_id == Some(id)
                    || h.jump_chain.contains(&id)
            }
            VaultObject::Group(g) => {
                g.parent_id == Some(id)
                    || g.inherited_credential_id == Some(id)
                    || g.inherited_jump_profile_id == Some(id)
            }
            VaultObject::JumpProfile(p) => p.chain.contains(&id),
            _ => false,
        };
        if hit {
            out.push(match &o {
                VaultObject::RdpHost(h) => format!("RDP host '{}'", h.name),
                VaultObject::Host(h) => format!("host '{}'", h.name),
                VaultObject::Group(g) => format!("group '{}'", g.name),
                VaultObject::JumpProfile(p) => format!("jump profile '{}'", p.name),
                other => format!("{:?} {}", other.kind(), other.id()),
            });
        }
    }
    out.sort();
    out
}

pub(crate) fn ensure_unreferenced(ws: &WorkingSet, id: ObjectId, what: &str) -> AppResult<()> {
    let refs = referrers(ws, id);
    if refs.is_empty() {
        Ok(())
    } else {
        Err(AppError::InUse {
            what: what.to_owned(),
            id: id.to_string(),
            used_by: refs.join(", "),
        })
    }
}

/// Extract a typed model from a `VaultObject`.
type Getter<M> = fn(&WorkingSet, ObjectId) -> Option<M>;

impl AppCore {
    /// Generic save: create (empty id) or update, validate, write, return
    /// the stored DTO.
    pub(crate) async fn save_dto<D: EditableDto>(
        &self,
        dto: D,
        get: Getter<D::Model>,
        wrap: fn(D::Model) -> VaultObject,
    ) -> AppResult<D> {
        let (_, u) = self.unlocked().await?;
        let ws = u.working();
        let (id, existing) = if dto.id_str().trim().is_empty() {
            (ObjectId::new(), None)
        } else {
            let id = parse_id("id", dto.id_str())?;
            let existing =
                get(ws, id).ok_or_else(|| AppError::not_found(format!("{:?}", D::KIND), id))?;
            (id, Some(existing))
        };
        let model = dto.to_model(id, existing.as_ref())?;
        let obj = wrap(model);
        validate_refs(ws, &obj)?;
        u.writer.put(obj).await?;
        let stored = get(ws, id).ok_or_else(|| AppError::internal("object vanished after save"))?;
        Ok(D::from_model(&stored))
    }

    pub(crate) async fn delete_object(
        &self,
        id: &str,
        kind: ObjectKind,
    ) -> AppResult<(ObjectId, std::sync::Arc<Unlocked>)> {
        let (_, u) = self.unlocked().await?;
        let id = parse_id("id", id)?;
        match u.working().kind_of(id) {
            Some(k) if k == kind => Ok((id, u)),
            _ => Err(AppError::not_found(format!("{kind:?}"), id)),
        }
    }

    // ---- hosts -----------------------------------------------------------------

    pub async fn list_hosts(&self) -> AppResult<Vec<HostDto>> {
        let (_, u) = self.unlocked().await?;
        let mut v: Vec<HostDto> = u
            .working()
            .hosts()
            .iter()
            .map(HostDto::from_model)
            .collect();
        v.extend(u.working().rdp_hosts().iter().map(HostDto::from_rdp));
        v.sort_by_key(|a| a.name.to_lowercase());
        Ok(v)
    }

    pub async fn get_host(&self, id: String) -> AppResult<HostDto> {
        let (_, u) = self.unlocked().await?;
        let id = parse_id("id", &id)?;
        u.working()
            .host(id)
            .map(|h| HostDto::from_model(&h))
            .or_else(|| u.working().rdp_host(id).map(|h| HostDto::from_rdp(&h)))
            .ok_or_else(|| AppError::not_found("host", id))
    }

    /// Resolve a host by id or (unique, case-insensitive) name.
    pub async fn find_host(&self, id_or_name: String) -> AppResult<HostDto> {
        let hosts = self.list_hosts().await?;
        if let Some(h) = hosts.iter().find(|h| h.id == id_or_name.trim()) {
            return Ok(h.clone());
        }
        let m: Vec<&HostDto> = hosts
            .iter()
            .filter(|h| h.name.eq_ignore_ascii_case(id_or_name.trim()))
            .collect();
        match m.as_slice() {
            [one] => Ok((*one).clone()),
            [] => Err(AppError::not_found("host", id_or_name)),
            _ => Err(AppError::invalid("host", "name is ambiguous; use the id")),
        }
    }

    pub async fn save_host(&self, host: HostDto) -> AppResult<HostDto> {
        if host.protocol == HostProtocol::Rdp {
            let (_, u) = self.unlocked().await?;
            let id = if host.id.trim().is_empty() {
                ObjectId::new()
            } else {
                parse_id("id", &host.id)?
            };
            let existing = u.working().rdp_host(id);
            if !host.id.trim().is_empty() && existing.is_none() {
                return Err(AppError::invalid(
                    "protocol",
                    "cannot change the connection type of an existing host",
                ));
            }
            let h = host.to_rdp_model(id, existing.as_ref())?;
            let object = VaultObject::RdpHost(h.clone());
            validate_refs(u.working(), &object)?;
            u.writer.put(object).await?;
            return Ok(HostDto::from_rdp(&h));
        }
        self.save_dto(host, WorkingSet::host, VaultObject::Host)
            .await
    }

    /// Delete a host and its tunnels; refused while other hosts or jump
    /// profiles route through it.
    pub async fn delete_host(&self, id: String) -> AppResult<()> {
        let (_, u) = self.unlocked().await?;
        let object_id = parse_id("id", &id)?;
        if let Some(h) = u.working().rdp_host(object_id) {
            ensure_unreferenced(u.working(), object_id, "RDP host")?;
            let inline = crate::host_auth::inline_credential(&h.host);
            u.writer.delete(object_id).await?;
            if let Some(c) = inline {
                crate::host_auth::delete_credential_if_unused(&u, c).await?;
            }
            return Ok(());
        }
        let (id, u) = self.delete_object(&id, ObjectKind::Host).await?;
        ensure_unreferenced(u.working(), id, "host")?;
        for t in u
            .working()
            .tunnels()
            .into_iter()
            .filter(|t| t.host_id == id)
        {
            let _ = u.ssh.tunnels.stop(t.id).await;
            u.writer.delete(t.id).await?;
        }
        let inline = u
            .working()
            .host(id)
            .and_then(|h| crate::host_auth::inline_credential(&h));
        u.writer.delete(id).await?;
        if let Some(c) = inline {
            crate::host_auth::delete_credential_if_unused(&u, c).await?;
        }
        Ok(())
    }

    // ---- groups ----------------------------------------------------------------

    pub async fn list_groups(&self) -> AppResult<Vec<GroupDto>> {
        let (_, u) = self.unlocked().await?;
        Ok(u.working()
            .groups()
            .iter()
            .map(GroupDto::from_model)
            .collect())
    }

    pub async fn save_group(&self, group: GroupDto) -> AppResult<GroupDto> {
        self.save_dto(group, WorkingSet::group, VaultObject::Group)
            .await
    }

    pub async fn delete_group(&self, id: String) -> AppResult<()> {
        let (id, u) = self.delete_object(&id, ObjectKind::Group).await?;
        ensure_unreferenced(u.working(), id, "group")?;
        u.writer.delete(id).await
    }

    // ---- jump profiles ---------------------------------------------------------

    pub async fn list_jump_profiles(&self) -> AppResult<Vec<JumpProfileDto>> {
        let (_, u) = self.unlocked().await?;
        Ok(u.working()
            .jump_profiles()
            .iter()
            .map(JumpProfileDto::from_model)
            .collect())
    }

    pub async fn save_jump_profile(&self, profile: JumpProfileDto) -> AppResult<JumpProfileDto> {
        self.save_dto(profile, WorkingSet::jump_profile, VaultObject::JumpProfile)
            .await
    }

    pub async fn delete_jump_profile(&self, id: String) -> AppResult<()> {
        let (id, u) = self.delete_object(&id, ObjectKind::JumpProfile).await?;
        ensure_unreferenced(u.working(), id, "jump profile")?;
        u.writer.delete(id).await
    }

    // ---- proxies ---------------------------------------------------------------

    pub async fn list_proxies(&self) -> AppResult<Vec<ProxyDto>> {
        let (_, u) = self.unlocked().await?;
        Ok(u.working()
            .proxies()
            .iter()
            .map(ProxyDto::from_model)
            .collect())
    }

    pub async fn save_proxy(&self, proxy: ProxyDto) -> AppResult<ProxyDto> {
        self.save_dto(proxy, WorkingSet::proxy, VaultObject::Proxy)
            .await
    }

    /// Set (`Some`) or clear (`None`) a proxy's password (Secret object).
    pub async fn set_proxy_password(
        &self,
        id: String,
        password: Option<String>,
    ) -> AppResult<ProxyDto> {
        let (_, u) = self.unlocked().await?;
        let id = parse_id("id", &id)?;
        let mut p = u
            .working()
            .proxy(id)
            .ok_or_else(|| AppError::not_found("proxy", id))?;
        let old = p.password_secret_id;
        p.password_secret_id = replace_secret(&u, old, password, SecretKind::Password).await?;
        p.updated_at = cc_protocol::Timestamp::now();
        let new = p.password_secret_id;
        u.writer.put(VaultObject::Proxy(p)).await?;
        if let Some(o) = old.filter(|o| Some(*o) != new) {
            u.writer.delete(o).await?;
        }
        Ok(ProxyDto::from_model(
            &u.working()
                .proxy(id)
                .ok_or_else(|| AppError::internal("proxy vanished"))?,
        ))
    }

    pub async fn delete_proxy(&self, id: String) -> AppResult<()> {
        let (id, u) = self.delete_object(&id, ObjectKind::Proxy).await?;
        ensure_unreferenced(u.working(), id, "proxy")?;
        let secret = u.working().proxy(id).and_then(|p| p.password_secret_id);
        u.writer.delete(id).await?;
        if let Some(s) = secret {
            u.writer.delete(s).await?;
        }
        Ok(())
    }

    // ---- tunnels ---------------------------------------------------------------

    pub async fn list_tunnels(&self) -> AppResult<Vec<TunnelDto>> {
        let (_, u) = self.unlocked().await?;
        Ok(u.working()
            .tunnels()
            .iter()
            .map(TunnelDto::from_model)
            .collect())
    }

    pub async fn save_tunnel(&self, tunnel: TunnelDto) -> AppResult<TunnelDto> {
        self.save_dto(tunnel, WorkingSet::tunnel, VaultObject::Tunnel)
            .await
    }

    pub async fn delete_tunnel(&self, id: String) -> AppResult<()> {
        let (id, u) = self.delete_object(&id, ObjectKind::Tunnel).await?;
        // Database connections may be routed through this tunnel.
        ensure_unreferenced(u.working(), id, "tunnel")?;
        let _ = u.ssh.tunnels.stop(id).await;
        u.writer.delete(id).await
    }

    // ---- snippets & notes ------------------------------------------------------

    pub async fn list_snippets(&self) -> AppResult<Vec<SnippetDto>> {
        let (_, u) = self.unlocked().await?;
        Ok(u.working()
            .snippets()
            .iter()
            .map(SnippetDto::from_model)
            .collect())
    }

    pub async fn save_snippet(&self, snippet: SnippetDto) -> AppResult<SnippetDto> {
        self.save_dto(snippet, WorkingSet::snippet, VaultObject::Snippet)
            .await
    }

    pub async fn delete_snippet(&self, id: String) -> AppResult<()> {
        let (id, u) = self.delete_object(&id, ObjectKind::Snippet).await?;
        u.writer.delete(id).await
    }

    pub async fn list_notes(&self) -> AppResult<Vec<NoteDto>> {
        let (_, u) = self.unlocked().await?;
        Ok(u.working()
            .notes()
            .iter()
            .map(NoteDto::from_model)
            .collect())
    }

    pub async fn save_note(&self, note: NoteDto) -> AppResult<NoteDto> {
        self.save_dto(note, WorkingSet::note, VaultObject::Note)
            .await
    }

    pub async fn delete_note(&self, id: String) -> AppResult<()> {
        let (id, u) = self.delete_object(&id, ObjectKind::Note).await?;
        u.writer.delete(id).await
    }

    // ---- known hosts -----------------------------------------------------------

    pub async fn list_known_hosts(&self) -> AppResult<Vec<KnownHostDto>> {
        let (_, u) = self.unlocked().await?;
        Ok(u.working()
            .known_hosts()
            .iter()
            .map(KnownHostDto::from_model)
            .collect())
    }

    /// Import `known_hosts` text (OpenSSH format incl. hashed names,
    /// `@cert-authority`, `@revoked`). Returns (imported, skipped lines).
    pub async fn import_known_hosts(&self, text: String) -> AppResult<KnownHostsImportDto> {
        let (_, u) = self.unlocked().await?;
        let (entries, errors) = cc_ssh_core::known_hosts::import_known_hosts(&text);
        let existing = u.working().known_hosts();
        let mut added = 0u32;
        for e in entries {
            let dup = existing
                .iter()
                .any(|k| k.host_pattern == e.host_pattern && k.public_key == e.public_key);
            if !dup {
                u.writer.put(VaultObject::KnownHost(e)).await?;
                added += 1;
            }
        }
        Ok(KnownHostsImportDto {
            imported: added,
            skipped: errors.len() as u32,
        })
    }

    /// Trust a host key manually (`key` = `ssh-ed25519 AAAA…`).
    pub async fn add_known_host(
        &self,
        host: String,
        port: u16,
        key: String,
    ) -> AppResult<KnownHostDto> {
        let host = host.trim().to_owned();
        if host.is_empty() || host.contains(char::is_whitespace) || port == 0 {
            return Err(AppError::invalid("host", "must be a host name and port"));
        }
        let pattern = cc_models::known_host::host_pattern(&host, port);
        let line = format!("{pattern} {}", key.trim());
        let (mut entries, errors) = cc_ssh_core::known_hosts::import_known_hosts(&line);
        let mut e = match (entries.pop(), errors.is_empty()) {
            (Some(e), true) => e,
            _ => return Err(AppError::invalid("key", "not an OpenSSH public key line")),
        };
        e.source = KnownHostSource::Manual;
        let (_, u) = self.unlocked().await?;
        let id = e.id;
        u.writer.put(VaultObject::KnownHost(e)).await?;
        u.working()
            .known_host(id)
            .map(|k| KnownHostDto::from_model(&k))
            .ok_or_else(|| AppError::internal("known host vanished"))
    }

    /// Delete a known host entry (e.g. after verifying a changed key).
    pub async fn remove_known_host(&self, id: String) -> AppResult<()> {
        let (id, u) = self.delete_object(&id, ObjectKind::KnownHost).await?;
        u.writer.delete(id).await
    }

    /// Mark every entry with this fingerprint as `@revoked`.
    pub async fn revoke_known_host_key(&self, fingerprint_sha256: String) -> AppResult<u32> {
        let (_, u) = self.unlocked().await?;
        let mut n = 0;
        for mut k in u.working().known_hosts() {
            if k.fingerprint_sha256 == fingerprint_sha256.trim() && !k.revoked {
                k.revoked = true;
                k.updated_at = cc_protocol::Timestamp::now();
                u.writer.put(VaultObject::KnownHost(k)).await?;
                n += 1;
            }
        }
        Ok(n)
    }

    /// Export the vault's known hosts in OpenSSH format.
    pub async fn export_known_hosts(&self) -> AppResult<String> {
        let (_, u) = self.unlocked().await?;
        Ok(cc_ssh_core::known_hosts::export_known_hosts(
            &u.working().known_hosts(),
        ))
    }

    // ---- vault settings --------------------------------------------------------

    /// The vault's settings (newest wins if a conflict produced two).
    pub async fn get_vault_settings(&self) -> AppResult<VaultSettingsDto> {
        let (owner, u) = self.unlocked().await?;
        let mut dto = u.working()
            .all_vault_settings()
            .into_iter()
            .max_by_key(|s| s.updated_at)
            .map(|s| {
                let mut dto = VaultSettingsDto::from_model(&s);
                dto.external_vaults = Some(u.working().external_vaults());
                dto
            })
            .ok_or_else(|| AppError::not_found("vault settings", "-"))?;
        crate::navigation_sync::project(&u, owner.profile_id.to_string(), &mut dto).await?;
        Ok(dto)
    }

    pub async fn save_vault_settings(&self, s: VaultSettingsDto) -> AppResult<VaultSettingsDto> {
        // Serialize settings updates and fence
        // this bounded writer transaction to the original profile/unlock.
        // save_dto cannot run under this guard: it obtains session() again.
        let (owner, u) = self.unlocked().await?;
        let _profile = self.hold_session(&owner).await?;
        let _unlock = owner.hold_unlocked(&u).await?;
        let ws = u.working();
        let newest = ws.all_vault_settings().into_iter().max_by_key(|s| s.updated_at);
        if s.edit_navigation {
            let profile = owner.profile_id.to_string();
            let settings = newest.as_ref().filter(|settings| {
                settings.id.to_string() == s.id && s.navigation_profile.as_ref() == Some(&profile)
            }).ok_or_else(|| AppError::invalid("navigation_profile", "profile changed"))?;
            crate::navigation_sync::save(&u, &s).await?;
            let mut result = VaultSettingsDto::from_model(settings);
            result.external_vaults = Some(ws.external_vaults());
            crate::navigation_sync::project(&u, profile, &mut result).await?;
            return Ok(result);
        }
        if let Some(original) = &s.original_external_vaults {
            // A catalog edit is independent of ordinary settings changes from any client.
            let settings = newest.as_ref().filter(|settings| settings.id.to_string() == s.id)
                .ok_or_else(|| AppError::invalid("external_vaults", "settings changed"))?;
            let rows = s.external_vaults.as_deref()
                .ok_or_else(|| AppError::invalid("external_vaults", "expected new catalog"))?;
            crate::external_vault_sync::save_changes(&u, original, rows).await?;
            let mut result = VaultSettingsDto::from_model(settings);
            result.external_vaults = Some(ws.external_vaults());
            crate::navigation_sync::project(&u, owner.profile_id.to_string(), &mut result).await?;
            return Ok(result);
        }
        // A sync conflict can produce two settings IDs. Preserve synced
        // settings from the newest object even when the caller edits an older ID.
        let legacy_payload = newest.as_ref().and_then(|s| s.legacy_payload.clone());
        let automation = newest.as_ref().and_then(|s| s.automation.clone());
        let (id, existing) = if s.id.trim().is_empty() {
            (newest.as_ref().map(|s| s.id).unwrap_or_else(ObjectId::new), newest)
        } else {
            let id = parse_id("id", &s.id)?;
            let existing = ws.vault_settings(id).ok_or_else(|| AppError::not_found("vault settings", id))?;
            (id, Some(existing))
        };
        let mut model = s.to_model(id, existing.as_ref())?;
        model.legacy_payload = legacy_payload;
        model.automation = automation;
        let object = VaultObject::VaultSettings(model);
        validate_refs(ws, &object)?;
        u.writer.put(object).await?;
        if !crate::ai::history_enabled(ws) {
            u.ssh.terminals.clear_command_histories();
        }
        let stored = ws
            .vault_settings(id)
            .ok_or_else(|| AppError::internal("settings vanished after save"))?;
        let mut result = VaultSettingsDto::from_model(&stored);
        result.external_vaults = Some(ws.external_vaults());
        crate::navigation_sync::project(&u, owner.profile_id.to_string(), &mut result).await?;
        Ok(result)
    }

    // ---- AI provider configs ---------------------------------------------------
    // The AI runtime (providers built from these configs, search index,
    // context provider, execution gate) lives in `crate::ai`.

    pub async fn list_ai_providers(&self) -> AppResult<Vec<AiProviderDto>> {
        let (_, u) = self.unlocked().await?;
        Ok(u.working()
            .ai_providers()
            .iter()
            .map(AiProviderDto::from_model)
            .collect())
    }

    /// Save a provider config; `is_default = true` clears the flag on the
    /// others.
    pub async fn save_ai_provider(&self, p: AiProviderDto) -> AppResult<AiProviderDto> {
        if p.id == crate::ai::DEVICE_LOCAL_PROVIDER_ID {
            return Err(AppError::invalid(
                "provider_id",
                "device-local provider cannot be saved in the vault",
            ));
        }
        let make_default = p.is_default;
        let saved = self
            .save_dto(p, WorkingSet::ai_provider, VaultObject::AiProvider)
            .await?;
        if make_default {
            let (_, u) = self.unlocked().await?;
            for mut other in u.working().ai_providers() {
                if other.is_default && other.id.to_string() != saved.id {
                    other.is_default = false;
                    other.updated_at = cc_protocol::Timestamp::now();
                    u.writer.put(VaultObject::AiProvider(other)).await?;
                }
            }
        }
        Ok(saved)
    }

    /// Set (`Some`) or clear (`None`) a provider's API key (Secret object;
    /// never returned by the facade).
    pub async fn set_ai_provider_api_key(
        &self,
        id: String,
        api_key: Option<String>,
    ) -> AppResult<AiProviderDto> {
        let (_, u) = self.unlocked().await?;
        let id = parse_id("id", &id)?;
        let mut p = u
            .working()
            .ai_provider(id)
            .ok_or_else(|| AppError::not_found("ai provider", id))?;
        let old = p.api_key_secret_id;
        p.api_key_secret_id = replace_secret(&u, old, api_key, SecretKind::ApiKey).await?;
        p.updated_at = cc_protocol::Timestamp::now();
        let new = p.api_key_secret_id;
        u.writer.put(VaultObject::AiProvider(p)).await?;
        if let Some(o) = old.filter(|o| Some(*o) != new) {
            u.writer.delete(o).await?;
        }
        Ok(AiProviderDto::from_model(
            &u.working()
                .ai_provider(id)
                .ok_or_else(|| AppError::internal("provider vanished"))?,
        ))
    }

    pub async fn delete_ai_provider(&self, id: String) -> AppResult<()> {
        let (id, u) = self.delete_object(&id, ObjectKind::AiProvider).await?;
        let secret = u
            .working()
            .ai_provider(id)
            .and_then(|p| p.api_key_secret_id);
        u.writer.delete(id).await?;
        if let Some(s) = secret {
            u.writer.delete(s).await?;
        }
        Ok(())
    }

    // ---- metadata --------------------------------------------------------------

    /// Revision / sync state / conflict origin of an object.
    pub async fn object_meta(&self, id: String) -> AppResult<ObjectMetaDto> {
        let (_, u) = self.unlocked().await?;
        let oid = parse_id("id", &id)?;
        let kind = u
            .working()
            .kind_of(oid)
            .ok_or_else(|| AppError::not_found("object", oid))?;
        // Sync state changes (push confirmations) are not object events:
        // read the stored row, not the working set.
        let stored = u
            .store()
            .stored(oid)
            .await?
            .ok_or_else(|| AppError::not_found("object", oid))?;
        Ok(ObjectMetaDto {
            id: oid.to_string(),
            kind,
            revision: stored.revision,
            local_state: stored.local_state,
            conflict_origin: stored.conflict_origin.map(|c| c.to_string()),
        })
    }

    /// Number of live objects in the open vault (incl. secrets).
    pub async fn object_count(&self) -> AppResult<u64> {
        let (_, u) = self.unlocked().await?;
        Ok(u.working().len() as u64)
    }
}

/// Write a new Secret for `value` (or none) and return its id. The caller
/// deletes the old secret after the referencing object was updated.
pub(crate) async fn replace_secret(
    u: &Unlocked,
    _old: Option<ObjectId>,
    value: Option<String>,
    kind: SecretKind,
) -> AppResult<Option<ObjectId>> {
    match value {
        Some(v) => {
            if v.is_empty() {
                return Err(AppError::invalid("secret", "must not be empty"));
            }
            let s = Secret::new(kind, SecretValue::new(v));
            let id = s.id;
            u.writer.put(VaultObject::Secret(s)).await?;
            Ok(Some(id))
        }
        None => Ok(None),
    }
}

/// Host lookup used by other modules.
pub(crate) fn host_of(u: &Unlocked, id: ObjectId) -> AppResult<Host> {
    u.working()
        .host(id)
        .ok_or_else(|| AppError::not_found("host", id))
}

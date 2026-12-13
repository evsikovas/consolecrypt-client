//! Closed public service history; persisted observations never become a grant.
use super::*;
use serde::{Deserialize, Serialize};

fn unavailable_at(stage: &'static str) -> AppError {
    AppError::invalid(
        "service",
        format!("service_unavailable_or_changed; stage={stage}"),
    )
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ReadReply {
    version: u8,
    namespace: String,
    signing: String,
    recipient: String,
    delegation: SignedServiceDelegation,
    jobs: Vec<Job>,
}
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
enum State {
    Running,
    Cancelling,
    Succeeded,
    Failed,
    Cancelled,
    Interrupted,
    Unknown,
}
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
enum Target {
    Known,
    Pending,
    Uncertain,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct Job {
    job_id: String,
    manifest_digest: String,
    schedule_id: String,
    local_slot: String,
    due_utc: u64,
    state: State,
    runner_state: State,
    target_outcome: Target,
    remote_changes_may_be_partial: bool,
    cancel_requested: Option<bool>,
    timed_out: Option<bool>,
    exit_code: Option<i32>,
    accepted_utc: String,
    updated_utc: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    started_utc: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    recap: Option<Recap>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    playbook: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    mode: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    target_count: Option<u64>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    events: Vec<RecordedEvent>,
}

#[derive(Serialize, Deserialize)]
#[serde(untagged)]
enum Recap {
    Totals(RecapCounts),
    Hosts(std::collections::BTreeMap<String, RecapCounts>),
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct RecapCounts {
    ok: u64,
    changed: u64,
    failures: u64,
    dark: u64,
    skipped: u64,
    rescued: u64,
    ignored: u64,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct RecordedEvent {
    sequence: u32,
    kind: EventKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    task: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    play: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    host: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    changed: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    output: Option<String>,
}
#[derive(Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
enum EventKind {
    PlaybookOnPlayStart,
    PlaybookOnTaskStart,
    RunnerOnOk,
    RunnerOnFailed,
    RunnerOnUnreachable,
    RunnerOnSkipped,
    PlaybookOnStats,
    RunnerSummary,
    WorkerError,
}

fn event_text(value: &Option<String>) -> bool {
    value.as_ref().is_none_or(|text| {
        !text.is_empty() && text.len() <= 512 && !text.chars().any(char::is_control)
    })
}

fn check_event(event: &RecordedEvent) -> bool {
    if !event_text(&event.task) || !event_text(&event.play) || !event_text(&event.host) {
        return false;
    }
    if event.output.as_ref().is_some_and(|output| {
        output.is_empty()
            || output.len() > 4096
            || output.chars().any(|c| {
                (c.is_control() && c != '\n' && c != '\t')
                    || ('\u{202a}'..='\u{202e}').contains(&c)
                    || ('\u{2066}'..='\u{2069}').contains(&c)
            })
    }) {
        return false;
    }
    match event.kind {
        EventKind::PlaybookOnPlayStart => {
            event.task.is_none() && event.host.is_none() && event.changed.is_none()
        }
        EventKind::PlaybookOnTaskStart => {
            event.play.is_none() && event.host.is_none() && event.changed.is_none()
        }
        EventKind::RunnerOnOk => event.play.is_none(),
        EventKind::RunnerOnFailed
        | EventKind::RunnerOnUnreachable
        | EventKind::RunnerOnSkipped => event.play.is_none() && event.changed.is_none(),
        _ => event.task.is_none() && event.play.is_none() && event.host.is_none() && event.changed.is_none(),
    }
}

fn check_recap(recap: &Option<Recap>) -> bool {
    fn counts(value: &RecapCounts) -> bool {
        [value.ok, value.changed, value.failures, value.dark, value.skipped, value.rescued, value.ignored]
            .into_iter()
            .all(|count| count <= 1_000_000_000)
    }
    match recap {
        None => true,
        Some(Recap::Totals(value)) => counts(value),
        Some(Recap::Hosts(hosts)) => {
            !hosts.is_empty()
                && hosts.len() <= 100
                && hosts.iter().all(|(host, value)| {
                    !host.is_empty()
                        && host.len() <= 512
                        && !host.chars().any(char::is_control)
                        && counts(value)
                })
        }
    }
}

fn check_job(job: &Job, policy: &SignedServiceDelegation) -> AppResult<()> {
    if job.events.len() > 50
        || job.events.iter().any(|event| !check_event(event))
        || job.events.first().is_some_and(|event| event.sequence == 0)
        || job
            .events
            .windows(2)
            .any(|pair| pair[0].sequence >= pair[1].sequence)
        || !check_recap(&job.recap)
        || !event_text(&job.playbook)
        || job.mode.as_ref().is_some_and(|mode| !matches!(mode.as_str(), "apply" | "check"))
        || job.target_count.is_some_and(|count| count > 10_000)
    {
        return Err(unavailable());
    }
    canonical_review(&job.job_id)?;
    canonical_review(&job.schedule_id)?;
    let body = policy.body();
    if job.schedule_id != body.schedule_id
        || !cc_models::automation::is_digest(&job.manifest_digest)
        || job.due_utc == 0
        || job.due_utc >= body.expires_at
        || job.local_slot.len() != 16
        || chrono::NaiveDateTime::parse_from_str(&job.local_slot, "%Y-%m-%dT%H:%M")
            .map_err(|_| unavailable())?
            .format("%Y-%m-%dT%H:%M")
            .to_string()
            != job.local_slot
    {
        return Err(unavailable());
    }
    for value in [&job.accepted_utc, &job.updated_utc]
        .into_iter()
        .chain(job.started_utc.as_ref())
    {
        if value.len() > 64
            || !value.ends_with('Z')
            || chrono::DateTime::parse_from_rfc3339(value).is_err()
        {
            return Err(unavailable());
        }
    }
    if matches!(job.runner_state, State::Running | State::Cancelling) {
        return if job.runner_state == job.state
            && job.remote_changes_may_be_partial
            && job.exit_code.is_none()
            && job.timed_out.is_none()
            && job.cancel_requested.is_none()
            && job.recap.is_none()
        {
            Ok(())
        } else {
            Err(unavailable())
        };
    }
    let uncertain = job.remote_changes_may_be_partial
        || job.target_outcome != Target::Known
        || job.runner_state == State::Unknown;
    if uncertain != job.remote_changes_may_be_partial
        || (uncertain && job.state != State::Unknown)
        || (!uncertain && job.state != job.runner_state)
        || (job.state == State::Succeeded
            && (job.exit_code != Some(0)
                || job.timed_out != Some(false)
                || job.cancel_requested != Some(false)))
    {
        return Err(unavailable());
    }
    Ok(())
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct HistoryAction {
    version: u8,
    profile_id: String,
    notification_scope_id: String,
    runner_id: String,
    expected_runner_revision: u64,
    run_id: Option<String>,
}

impl AppCore {
    pub async fn automation_service_results_json(&self, input: String) -> AppResult<String> {
        self.service_history_action(parse(&input, 4096)?, None)
            .await
    }

    pub async fn automation_service_delete_result_json(&self, input: String) -> AppResult<String> {
        #[derive(Deserialize)]
        #[serde(deny_unknown_fields, rename_all = "camelCase")]
        struct Delete {
            scope: HistoryAction,
            job_id: String,
            manifest_digest: String,
            policy_digest: String,
        }
        let request: Delete = parse(&input, 4096)?;
        let job = canonical_review(&request.job_id)?;
        if !cc_models::automation::is_digest(&request.manifest_digest)
            || !cc_models::automation::is_digest(&request.policy_digest)
        {
            return Err(unavailable());
        }
        self.service_history_action(
            request.scope,
            Some((job, request.manifest_digest, request.policy_digest)),
        )
        .await
    }

    async fn service_history_action(
        &self,
        request: HistoryAction,
        delete: Option<(Uuid, String, String)>,
    ) -> AppResult<String> {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(60);
        let original_auth = crate::session_provenance::OriginalSessionAuth::capture(self)?;
        let work = async {
            let frame = Frame::capture(
                self,
                request.version,
                &request.profile_id,
                &request.notification_scope_id,
            )
            .await?;
            let original_mutation = frame
                .unlock
                .upgrade()
                .ok_or(AppError::VaultLocked)?
                .working()
                .mutation_stamp();
            let saved = saved(
                self,
                &frame,
                &request.runner_id,
                Some(request.expected_runner_revision),
            )
            .await?;
            let config = saved.configuration.as_ref().ok_or_else(unavailable)?;
            let (_, identity) = config.service_remote()?;
            let parent = canonical_review(&request.runner_id)?;
            let run = request
                .run_id
                .as_deref()
                .map(canonical_review)
                .transpose()?;
            let ledger = owner_ledger::OwnerLedger::capture_weak(
                self,
                frame.owner.clone(),
                frame.unlock.clone(),
            )
            .await?;
            let ledger = Arc::new(if let Some(run) = run {
                ledger.for_run(parent, run)?
            } else {
                ledger
            });
            let owner_scope = ledger.original_owner_scope()?;
            let u = frame.unlock.upgrade().ok_or(AppError::VaultLocked)?;
            let mut shutdown = u.sharing_shutdown.subscribe();
            drop(u);
            let observed = async {
                let snapshot = ledger
                    .read_history(self, request.expected_runner_revision)
                    .await
                    .map_err(|_| unavailable_at("owner_history"))?;
                let service = run.unwrap_or(parent);
                let row = snapshot
                    .records()
                    .iter()
                    .find(|r| r.service_id == service)
                    .cloned()
                    .ok_or_else(|| unavailable_at("owner_history_record"))?;
                let hash = |bytes: &[u8]| hex::encode(sha2::Sha256::digest(bytes));
                let mut filter = json!({"namespace":row.node_local_profile,"service_id":row.service_id,"tenant":ledger.recorded_tenant(),
            "owner_id":frame.owner.device_id(),"owner_epoch":row.owner_epoch,"owner_key_sha256":hash(&frame.owner.identity().public_keys().signing),
            "signer_sha256":row.signer_fingerprint,"recipient_sha256":row.recipient_fingerprint,"policy_digest":row.policy_digest});
                if let Some((job, manifest, policy)) = &delete {
                    if policy != &row.policy_digest {
                        return Err(unavailable());
                    }
                    frame.current(self).await?;
                    let u = frame.unlock.upgrade().ok_or(AppError::VaultLocked)?;
                    let _profile = self.hold_session(&frame.owner).await?;
                    let _unlock = frame.owner.hold_unlocked(&u).await?;
                    frame.check(&u)?;
                    filter["deleteOutput"] = owner_scope.with_current(&frame.owner, || {
                        u.working()
                            .tunnel_io_at_version(original_mutation, || {
                                frame
                                    .owner
                                    .identity()
                                    .sign_service_result_deletion(
                                        service,
                                        *job,
                                        policy,
                                        manifest,
                                        now()?,
                                    )
                                    .map_err(|_| unavailable())
                            })
                            .ok_or_else(unavailable)?
                    })?;
                }
                let raw = self
                    .automation_service_results_original(
                        frame.owner.clone(),
                        frame.unlock.clone(),
                        &request.runner_id,
                        request.expected_runner_revision,
                        config,
                        run,
                        filter,
                        owner_scope.clone(),
                        deadline,
                    )
                    .await?;
                let reply: ReadReply = serde_json::from_value(raw)
                    .map_err(|_| unavailable_at("reply_decode"))?;
                if reply.version != 1 || reply.jobs.len() > 32 {
                    return Err(unavailable_at("reply_envelope"));
                }
                let namespace = ServiceLocalNamespace {
                    version: 1,
                    identity_id: run.unwrap_or(canonical_review(identity)?),
                    key_epoch: 1,
                    namespace: reply.namespace.clone(),
                };
                let public = cc_crypto_core::DevicePublicKeys {
                    signing: hex::decode(&reply.signing)
                        .map_err(|_| unavailable())?
                        .try_into()
                        .map_err(|_| unavailable())?,
                    encryption: hex::decode(&reply.recipient)
                        .map_err(|_| unavailable())?
                        .try_into()
                        .map_err(|_| unavailable())?,
                };
                namespace
                    .validate_public(&public)
                    .map_err(|_| unavailable_at("namespace"))?;
                let policy = &reply.delegation;
                SignedServiceDelegation::verify_json(
                    &policy.to_json().map_err(|_| unavailable())?,
                    &frame.owner.device_id().to_string(),
                    &frame.owner.identity().public_keys(),
                    &ledger.recorded_tenant(),
                    policy.body().issued_at,
                )
                .map_err(|_| unavailable_at("delegation_signature"))?;
                policy_metadata_matches(
                    &row,
                    &reply.namespace,
                    &reply.signing,
                    &reply.recipient,
                    policy,
                )
                .map_err(|_| unavailable_at("policy_metadata"))?;
                let mut seen = BTreeSet::new();
                for job in &reply.jobs {
                    if !seen.insert(&job.job_id) {
                        return Err(unavailable_at("duplicate_job"));
                    }
                    check_job(job, policy).map_err(|_| unavailable_at("job_validation"))?;
                    if delete
                        .as_ref()
                        .is_some_and(|(id, _, _)| id.to_string() == job.job_id)
                    {
                        return Err(unavailable());
                    }
                }
                let final_snapshot = ledger
                    .read(self)
                    .await
                    .map_err(|_| unavailable_at("final_ledger"))?;
                if final_snapshot
                    .records()
                    .iter()
                    .find(|r| r.service_id == service)
                    != Some(&row)
                {
                    return Err(unavailable_at("final_ledger_record"));
                }
                if delete.is_some() {
                    ledger
                        .remove_immediate_run(
                            self,
                            service,
                            row.policy_digest.clone(),
                            policy.body().schedule_id.clone(),
                        )
                        .await?;
                }
                frame.current(self).await?;
                let u = frame.unlock.upgrade().ok_or(AppError::VaultLocked)?;
                let _profile = self.hold_session(&frame.owner).await?;
                let _unlock = frame.owner.hold_unlocked(&u).await?;
                frame.check(&u)?;
                if u.working().mutation_stamp() != original_mutation {
                    return Err(unavailable_at("working_set_changed"));
                }
                owner_scope.check(&frame.owner, &u)?;
                if tokio::time::Instant::now() >= deadline {
                    return Err(unavailable());
                }
                owner_scope.with_current(&frame.owner, || {
                    u.working().tunnel_io_at_version(original_mutation, || {
                        // Recheck AFTER auth/version guard acquisition; a synchronous
                        // mutex wait can outlive the original timer in this poll.
                        frame.check(&u)?;
                        owner_scope.check(&frame.owner,&u)?;
                        if tokio::time::Instant::now()>=deadline{return Err(unavailable());}
                        let output=encode(json!({"version":1,"profileId":frame.owner.profile_id,"notificationScopeId":frame.scope,
                            "runnerId":request.runner_id,"serviceId":service,"policyDigest":row.policy_digest,"resultsAvailable":true,"jobs":reply.jobs}))?;
                        if output.len()>65536{return Err(unavailable());}
                        Ok(output)
                    }).ok_or_else(unavailable)?
                })
            };
            tokio::select! {biased;
                _=owner_scope.cancelled()=>Err(unavailable()),
                _=frame.owner.automation.stopped.cancelled()=>Err(unavailable()),
                _=shutdown.changed()=>Err(AppError::VaultLocked),
                _=tokio::time::sleep_until(deadline)=>Err(unavailable()),
                result=observed=>result,
            }
        };
        tokio::select! {biased;
            _=original_auth.cancelled()=>Err(unavailable()),
            _=tokio::time::sleep_until(deadline)=>Err(unavailable()),
            result=work=>result,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn current_agent_history_shape_decodes_without_reply_rejection() {
        let job: Job = serde_json::from_value(json!({
            "jobId": "b0000000-0000-4000-8000-00000000000b",
            "manifestDigest": "a".repeat(64),
            "scheduleId": "c0000000-0000-4000-8000-00000000000c",
            "localSlot": "2026-12-11T13:56",
            "dueUtc": 1,
            "state": "succeeded",
            "runnerState": "succeeded",
            "targetOutcome": "known",
            "remoteChangesMayBePartial": false,
            "cancelRequested": false,
            "timedOut": false,
            "exitCode": 0,
            "acceptedUtc": "2026-12-11T13:56:00Z",
            "updatedUtc": "2026-12-11T13:57:00Z",
            "playbook": "playbook.yml",
            "mode": "apply",
            "targetCount": 4,
            "recap": {
                "192.0.2.10": {"ok":3,"changed":1,"failures":0,"dark":0,"skipped":0,"rescued":0,"ignored":0}
            },
            "events": [{
                "sequence": 1,
                "kind": "runner_on_ok",
                "host": "192.0.2.10",
                "task": "Gather facts",
                "changed": false,
                "output": "TASK [Gather facts]\nok: [192.0.2.10]"
            }]
        }))
        .unwrap();
        assert_eq!(job.playbook.as_deref(), Some("playbook.yml"));
        assert_eq!(job.target_count, Some(4));
        assert!(check_event(&job.events[0]));
        assert!(check_recap(&job.recap));
        let roundtrip: Job = serde_json::from_value(serde_json::to_value(job).unwrap()).unwrap();
        assert_eq!(roundtrip.events[0].output.as_deref(), Some("TASK [Gather facts]\nok: [192.0.2.10]"));
    }
}

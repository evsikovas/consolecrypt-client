use crate::{rabbit::Rabbit, Error, Result, MAX_ROWS};
use reqwest::Method;
use serde::Deserialize;
use serde_json::{json, Map, Value};

#[derive(Debug, Clone, Copy, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RabbitResource {
    Nodes,
    Connections,
    Channels,
    Consumers,
    Exchanges,
    Bindings,
    Queues,
    Users,
    Permissions,
    Policies,
    Vhosts,
}

pub(crate) fn default_page_size() -> u32 {
    50
}

impl RabbitResource {
    fn endpoint(self) -> (&'static str, &'static str) {
        match self {
            Self::Nodes => ("nodes", "name,type,running,uptime,mem_used,mem_limit,mem_alarm,disk_free,disk_free_limit,disk_free_alarm,fd_used,fd_total,sockets_used,sockets_total,proc_used,proc_total,run_queue,processors"),
            Self::Connections => ("connections", "name,node,vhost,user,state,protocol,peer_host,peer_port,host,port,channels,ssl,connected_at,recv_oct,send_oct,recv_oct_details,send_oct_details"),
            Self::Channels => ("channels", "name,node,number,user,vhost,state,consumer_count,messages_unacknowledged,prefetch_count,confirm,transactional,connection_details"),
            Self::Consumers => ("consumers", "consumer_tag,queue,channel_details,ack_required,exclusive,prefetch_count,active,activity_status"),
            Self::Exchanges => ("exchanges", "name,vhost,type,durable,auto_delete,internal,arguments"),
            Self::Bindings => ("bindings", "source,vhost,destination,destination_type,routing_key,arguments,properties_key"),
            Self::Queues => ("queues", "name,vhost,type,state,node,durable,auto_delete,exclusive,consumers,messages,messages_ready,messages_unacknowledged,arguments"),
            Self::Users => ("users", "name,tags"),
            Self::Permissions => ("permissions", "user,vhost,configure,read,write"),
            Self::Policies => ("policies", "name,vhost,pattern,apply-to,definition,priority"),
            Self::Vhosts => ("vhosts", "name,description,tags,tracing,default_queue_type,protected_from_deletion,metadata,cluster_state,messages,messages_ready,messages_unacknowledged"),
        }
    }
}

fn select(row: &Value, columns: &str) -> Result<Value> {
    let fields = row.as_object().ok_or(Error::Protocol)?;
    let mut result = Map::new();
    for key in columns.split(',') {
        if let Some(value) = fields.get(key) {
            result.insert(key.to_owned(), value.clone());
        }
    }
    Ok(Value::Object(result))
}

fn paginate(data: Value, resource: RabbitResource, page: u32, size: u32) -> Result<Value> {
    let columns = resource.endpoint().1;
    let page = usize::try_from(page).map_err(|_| Error::Invalid)?;
    let size = usize::try_from(size).map_err(|_| Error::Invalid)?;
    let (slice, count, pages) = if let Some(rows) = data.as_array() {
        // Nodes, consumers and several configuration endpoints return a flat array.
        if rows.len() > MAX_ROWS {
            return Err(Error::Limit);
        }
        let start = (page - 1).saturating_mul(size).min(rows.len());
        (
            &rows[start..(start + size).min(rows.len())],
            rows.len() as u64,
            rows.len().div_ceil(size) as u64,
        )
    } else {
        let items = data["items"].as_array().ok_or(Error::Protocol)?;
        if items.len() > size {
            return Err(Error::Limit);
        }
        let total = data["total_count"].as_u64().ok_or(Error::Protocol)?;
        let pages = data["page_count"].as_u64().ok_or(Error::Protocol)?;
        (items.as_slice(), total, pages)
    };
    // Apply columns again even when a server/plugin ignored the query. In
    // particular, user lists may contain password_hash and hashing_algorithm.
    let items = slice
        .iter()
        .map(|r| select(r, columns))
        .collect::<Result<Vec<_>>>()?;
    Ok(
        json!([{"items":items, "total_count":count, "page_count":pages, "page":page, "page_size":size}]),
    )
}

impl Rabbit {
    pub(crate) async fn overview(&self) -> Result<Value> {
        let mut query = Vec::new();
        for (age, incr) in [
            ("lengths_age", "lengths_incr"),
            ("msg_rates_age", "msg_rates_incr"),
            ("data_rates_age", "data_rates_incr"),
        ] {
            query.push((age, "60".to_owned()));
            query.push((incr, "5".to_owned()));
        }
        let row = self
            .request::<Value>(Method::GET, &["overview"], &query, None)
            .await?;
        let fields = "cluster_name,rabbitmq_version,management_version,erlang_version,erlang_full_version,node,queue_totals,message_stats,object_totals,statistics_level,sample_retention_policies,exchange_types";
        Ok(json!([select(&row, fields)?]))
    }

    pub(crate) async fn management_list(
        &self,
        resource: RabbitResource,
        page: u32,
        page_size: u32,
    ) -> Result<Value> {
        if page == 0 || !(1..=100).contains(&page_size) {
            return Err(Error::Invalid);
        }
        let (endpoint, columns) = resource.endpoint();
        let mut query = vec![("columns", columns.to_owned())];
        if matches!(resource, RabbitResource::Queues | RabbitResource::Exchanges |
            RabbitResource::Channels | RabbitResource::Connections | RabbitResource::Users) {
            query.extend([("page", page.to_string()), ("page_size", page_size.to_string()),
                          ("pagination", "true".into())]);
        }
        let data = self
            .request::<Value>(Method::GET, &[endpoint], &query, None)
            .await?;
        paginate(data, resource, page, page_size)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn bounds_pages_and_removes_user_hashes_from_flat_and_paged_lists() {
        let rows =
            json!([{"name":"a"},{"name":"b","tags":["monitoring"],"password_hash":"sensitive"}]);
        let paged = paginate(rows.clone(), RabbitResource::Users, 2, 1).unwrap();
        assert_eq!(
            paged[0]["items"],
            json!([{"name":"b","tags":["monitoring"]}])
        );
        assert_eq!(paged[0]["page_count"], 2);
        assert_eq!(paged[0]["total_count"], 2);
        let page = json!({"page_count":2,"total_count":2,"items":[rows[1].clone()]});
        assert_eq!(paginate(page, RabbitResource::Users, 2, 1).unwrap(), paged);
    }
}

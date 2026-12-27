//! reqwest, with its pool.

use crate::{Client, Exchange};
use reqwest::Version;
use std::sync::Arc;
use tokio::runtime::Runtime;

struct Shared {
    exchange: Exchange,
    client: reqwest::Client,
    url: reqwest::Url,
    version: Version,
}

pub struct ReqwestClient {
    runtime: Runtime,
    shared: Arc<Shared>,
    is_asked: bool,
}

impl ReqwestClient {
    pub fn new(exchange: Exchange, has_threads: bool) -> Self {
        let runtime = exchange.runtime(has_threads);
        let _guard = runtime.enter();
        let root = reqwest::Certificate::from_pem(&std::fs::read(&exchange.roots).unwrap()).unwrap();
        let builder = reqwest::Client::builder().tls_certs_only([root]).no_proxy().user_agent("bench").gzip(exchange.decodes);
        let (builder, version) = match exchange.version {
            1 => (builder.http1_only(), Version::HTTP_11),
            2 => (builder, Version::HTTP_2),
            _ => (builder.http3_prior_knowledge(), Version::HTTP_3),
        };
        // (No connection is kept when each request is to have its own.)
        let builder = if exchange.is_fresh { builder.pool_max_idle_per_host(0) } else { builder };
        let (client, url) = (builder.build().unwrap(), exchange.url.parse().unwrap());
        drop(_guard);
        ReqwestClient { runtime, shared: Arc::new(Shared { exchange, client, url, version }), is_asked: false }
    }
}

impl Shared {
    async fn run_share(self: Arc<Self>, count: usize) -> Result<(usize, bool), reqwest::Error> {
        let (mut total, mut is_asked) = (0, true);
        for _ in 0..count {
            let request = match self.exchange.body {
                Some(body) => self.client.post(self.url.clone()).body(body),
                None => self.client.get(self.url.clone()),
            }.version(self.version);
            let mut response = request.send().await?;
            is_asked &= response.status() == 200 && response.version() == self.version;
            while let Some(chunk) = response.chunk().await? { total += chunk.len(); }
        }
        Ok((total, is_asked))
    }
}

impl Client for ReqwestClient {
    fn run(&mut self, count: usize) -> i64 {
        let shared = &self.shared;
        let share = shared.exchange.share(count);
        let result = self.runtime.block_on(async {
            if shared.exchange.width == 1 { return shared.clone().run_share(share).await; }
            let tasks: Vec<_> = (0..shared.exchange.width).map(|_| tokio::spawn(shared.clone().run_share(share))).collect();
            let (mut total, mut is_asked) = (0, true);
            for task in tasks {
                let (bytes, asked) = task.await.unwrap()?;
                total += bytes;
                is_asked &= asked;
            }
            Ok((total, is_asked))
        });
        match result {
            Ok((total, is_asked)) => { self.is_asked = is_asked; total as i64 }
            Err(error) => { eprintln!("reqwest: {error:?}"); -1 }
        }
    }

    fn is_asked(&self) -> bool { self.is_asked }
}

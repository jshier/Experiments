//! ureq, whose calls block: a thread and an agent for each request at a time.

use crate::{Client, Exchange};
use std::io::Read;
use ureq::tls::{Certificate, RootCerts, TlsConfig};

struct Lane {
    agent: ureq::Agent,
    buffer: Vec<u8>,
}

pub struct UreqClient {
    exchange: Exchange,
    lanes: Vec<Lane>,
    is_asked: bool,
}

impl UreqClient {
    pub fn new(exchange: Exchange) -> Self {
        let root = Certificate::from_pem(&std::fs::read(&exchange.roots).unwrap()).unwrap();
        let tls = TlsConfig::builder().root_certs(RootCerts::new_with_certs(&[root])).build();
        let config = ureq::Agent::config_builder().tls_config(tls).proxy(None).user_agent("bench")
            .max_idle_connections(if exchange.is_fresh { 0 } else { 10 }).build();
        let lanes = (0..exchange.width).map(|_| Lane { agent: config.new_agent(), buffer: vec![0; 128 << 10] }).collect();
        UreqClient { exchange, lanes, is_asked: false }
    }
}

impl Lane {
    fn run(&mut self, exchange: &Exchange, count: usize) -> Result<(usize, bool), ureq::Error> {
        let (mut total, mut is_asked) = (0, true);
        for _ in 0..count {
            let mut response = match exchange.body {
                Some(body) => self.agent.post(&exchange.url).send(body)?,
                None => {
                    let request = self.agent.get(&exchange.url);
                    (if exchange.decodes { request } else { request.header("accept-encoding", "identity") }).call()?
                }
            };
            is_asked &= response.status() == 200 && response.version() == http::Version::HTTP_11;
            let mut reader = response.body_mut().as_reader();
            loop {
                let count = reader.read(&mut self.buffer)?;
                if count == 0 { break; }
                total += count;
            }
        }
        Ok((total, is_asked))
    }
}

impl Client for UreqClient {
    fn run(&mut self, count: usize) -> i64 {
        let (exchange, share) = (&self.exchange, self.exchange.share(count));
        let results: Vec<_> = if self.lanes.len() == 1 { vec![self.lanes[0].run(exchange, share)] } else {
            std::thread::scope(|scope| {
                let threads: Vec<_> = self.lanes.iter_mut().map(|lane| scope.spawn(move || lane.run(exchange, share))).collect();
                threads.into_iter().map(|thread| thread.join().unwrap()).collect()
            })
        };
        let mut total = 0;
        self.is_asked = true;
        for result in results {
            match result {
                Ok((bytes, asked)) => { total += bytes as i64; self.is_asked &= asked; }
                Err(error) => { eprintln!("ureq: {error}"); return -1; }
            }
        }
        total
    }

    fn is_asked(&self) -> bool { self.is_asked }
}

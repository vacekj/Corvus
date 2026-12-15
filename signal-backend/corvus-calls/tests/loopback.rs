//! Two call managers call each other through real `signal-call-tunnel` processes; the CallMessages
//! go straight from one to the other instead of through Signal's servers. Covers startCall,
//! the offer/answer/ICE relay, acceptCall, CONNECTED on both sides and the hangup.
//!
//! Needs the tunnel and the BlackHole devices, so it runs only with SIGNAL_CALL_TUNNEL_BIN set:
//!   SIGNAL_CALL_TUNNEL_BIN=/Applications/Corvus.app/Contents/MacOS/signal-call-tunnel \
//!       cargo test -p corvus-calls --test loopback -- --nocapture

use std::cell::RefCell;
use std::rc::Rc;
use std::time::Duration;

use corvus_calls::{CallBackend, CallError, CallHandle, CallManagerConfig, IceServer, IncomingCallMessage, Peer};
use presage::libsignal_service::prelude::Uuid;
use presage::proto::CallMessage;
use serde_json::{Value, json};
use tokio::sync::mpsc::UnboundedReceiver;

struct Loop {
    me: Peer,
    device: u32,
    key: Vec<u8>,
    other: Rc<RefCell<Option<(CallHandle, Peer, Vec<u8>)>>>,
}

impl CallBackend for Loop {
    fn local_device_id(&self) -> u32 {
        self.device
    }
    async fn resolve_recipient(&self, _recipient: &str) -> Result<Peer, CallError> {
        Ok(self.other.borrow().as_ref().unwrap().1.clone())
    }
    async fn send_call_message(&self, _peer: &Peer, message: CallMessage) -> Result<(), CallError> {
        let (h, ..) = self.other.borrow().clone().unwrap();
        h.call_message(IncomingCallMessage {
            sender: self.me.clone(),
            sender_device: self.device,
            message,
            age: Duration::ZERO,
        });
        Ok(())
    }
    async fn turn_servers(&self) -> Result<Vec<IceServer>, CallError> {
        Ok(Vec::new())
    }
    async fn local_identity_key(&self) -> Result<Vec<u8>, CallError> {
        Ok(self.key.clone())
    }
    async fn remote_identity_key(&self, _peer: &Peer) -> Result<Vec<u8>, CallError> {
        Ok(self.other.borrow().as_ref().unwrap().2.clone())
    }
}

async fn state(events: &mut UnboundedReceiver<Value>, wanted: &str) -> Value {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(30);
    loop {
        let ev = tokio::time::timeout_at(deadline, events.recv())
            .await
            .unwrap_or_else(|_| panic!("no {wanted} within 30 s"))
            .expect("events closed");
        println!("{ev}");
        let p = &ev["params"];
        let p = if p.is_object() && p.get("result").is_some() { &p["result"] } else { p };
        if p["state"] == wanted {
            return p.clone();
        }
        assert_ne!(p["state"], "ENDED", "call ended: {ev}");
    }
}

#[test]
fn two_managers_connect_through_real_tunnels() {
    let Some(tunnel) = std::env::var_os("SIGNAL_CALL_TUNNEL_BIN").filter(|t| !t.is_empty()) else {
        eprintln!("SIGNAL_CALL_TUNNEL_BIN not set: skipped");
        return;
    };
    let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    tokio::task::LocalSet::new().block_on(&rt, async move {
        let a_peer = Peer::new(Uuid::from_u128(0xa), Some("+15550000001".into()));
        let b_peer = Peer::new(Uuid::from_u128(0xb), Some("+15550000002".into()));
        let mut a_key = vec![5u8];
        a_key.extend([1u8; 32]);
        let mut b_key = vec![5u8];
        b_key.extend([2u8; 32]);
        let a_other = Rc::new(RefCell::new(None));
        let b_other = Rc::new(RefCell::new(None));
        let config = CallManagerConfig { tunnel_command: vec![tunnel], ..Default::default() };
        let (a, a_driver, mut a_events) = corvus_calls::new(
            Loop { me: a_peer.clone(), device: 1, key: a_key.clone(), other: a_other.clone() },
            config.clone(),
        );
        let (b, b_driver, mut b_events) = corvus_calls::new(
            Loop { me: b_peer.clone(), device: 1, key: b_key.clone(), other: b_other.clone() },
            config,
        );
        *a_other.borrow_mut() = Some((b.clone(), b_peer.clone(), b_key));
        *b_other.borrow_mut() = Some((a.clone(), a_peer.clone(), a_key));
        tokio::task::spawn_local(a_driver.run());
        tokio::task::spawn_local(b_driver.run());

        a.handle_rpc("subscribeCallEvents", &json!({})).await.unwrap().unwrap();
        b.handle_rpc("subscribeCallEvents", &json!({})).await.unwrap().unwrap();
        let started = a.handle_rpc("startCall", &json!({"recipient": "+15550000002"})).await.unwrap().unwrap();
        println!("startCall: {started}");

        let ringing = state(&mut b_events, "RINGING_INCOMING").await;
        let id = ringing["callId"].clone();
        b.handle_rpc("acceptCall", &json!({"callId": id})).await.unwrap().unwrap();
        state(&mut b_events, "CONNECTED").await;
        state(&mut a_events, "CONNECTED").await;

        tokio::time::sleep(Duration::from_secs(2)).await;
        a.handle_rpc("hangupCall", &json!({"callId": started["callId"]})).await.unwrap().unwrap();
        state(&mut b_events, "ENDED").await;
        a.shutdown().await;
        b.shutdown().await;
    });
}

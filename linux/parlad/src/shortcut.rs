use crate::portal::{self, DESKTOP, ROOT};
use crate::session::Command;
use anyhow::{Context, Result};
use std::collections::HashMap;
use std::future::{poll_fn, Future};
use std::path::Path;
use std::pin::Pin;
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::Mutex;
use tokio::task::JoinHandle;
use zbus::export::futures_core::Stream;
use zbus::proxy::{OwnerChangedStream, SignalStream};
use zbus::zvariant::{ObjectPath, OwnedObjectPath, OwnedValue, Value};
use zbus::{Connection, Proxy};

const APP: &str = "io.github.wannabeepolymath.parla";
const ID: &str = "hold-to-talk";
type Fields = HashMap<String, OwnedValue>;
type Shortcuts = Vec<(String, Fields)>;

struct Listener {
    session: OwnedObjectPath,
    signals: SignalStream<'static>,
    closed: SignalStream<'static>,
    owner: OwnerChangedStream<'static>,
}

async fn connect() -> Result<(Listener, Shortcuts)> {
    // Register before even constructing a portal proxy (it can fetch properties).
    let bus = Connection::session().await?;
    bus.call_method(
        Some(DESKTOP),
        ROOT,
        Some("org.freedesktop.host.portal.Registry"),
        "Register",
        &(APP, HashMap::<&str, Value>::new()),
    )
    .await
    .context("cannot register Parla with the desktop portal")?;
    let remote = Proxy::new(&bus, DESKTOP, ROOT, "org.freedesktop.portal.GlobalShortcuts").await?;
    let owner = remote.receive_owner_changed().await?;
    let (session, closed) = portal::create_session(&remote)
        .await
        .context("cannot open a global shortcuts session")?;
    // One stream preserves press/release order, including across a slow microphone open.
    let signals = remote.receive_all_signals().await?;
    let shortcuts = vec![(
        ID,
        HashMap::from([
            ("description", Value::from("Hold to dictate")),
            ("preferred_trigger", Value::from("F9")),
        ]),
    )];
    let options = HashMap::from([("handle_token", Value::from("BindShortcuts"))]);
    let mut reply = portal::request(&remote, "BindShortcuts", (&session, shortcuts, "", options)).await?;
    let bound = Shortcuts::try_from(reply.remove("shortcuts").context("desktop returned no shortcuts")?)?;
    Ok((
        Listener {
            session,
            signals,
            closed,
            owner,
        },
        bound,
    ))
}

#[derive(Default)]
struct Hold {
    down: bool,
}

impl Hold {
    fn signal(&mut self, ours: &str, session: &str, id: &str, member: &str) -> Option<Command> {
        if ours != session || id != ID {
            return None;
        }
        match (member, self.down) {
            ("Activated", false) => {
                self.down = true;
                Some(Command::Start)
            }
            ("Deactivated", true) => {
                self.down = false;
                Some(Command::Stop)
            }
            _ => None,
        }
    }

    fn closed(self) -> Option<Command> {
        self.down.then_some(Command::Cancel)
    }
}

async fn next<S: Stream + Unpin>(stream: &mut S) -> Option<S::Item> {
    poll_fn(|cx| Pin::new(&mut *stream).poll_next(cx)).await
}

impl Listener {
    async fn listen<F: Future<Output = String>>(mut self, dispatch: impl Fn(Command) -> F) {
        let mut hold = Hold::default();
        loop {
            let msg = tokio::select! {
                biased;
                _ = next(&mut self.closed) => break,
                _ = next(&mut self.owner) => break,
                msg = next(&mut self.signals) => match msg {
                    Some(msg) => msg,
                    None => break,
                },
            };
            let header = msg.header();
            let Some(member) = header.member() else { continue };
            let body = msg.body();
            let Ok((session, id, _, _)) = body.deserialize::<(ObjectPath, &str, u64, Fields)>() else {
                continue;
            };
            if let Some(cmd) = hold.signal(self.session.as_str(), session.as_str(), id, member.as_str()) {
                dispatch(cmd).await;
            }
        }
        if let Some(cmd) = hold.closed() {
            dispatch(cmd).await;
        }
        eprintln!("parlad: shortcut session closed, run parlactl bind-key to reconnect");
    }
}

pub struct Binding {
    trigger: String,
    task: JoinHandle<()>,
}

type Slot = Arc<Mutex<Option<Binding>>>;

async fn bind_at<T>(path: &Path, request: impl Future<Output = Result<(T, Shortcuts)>>) -> Result<(T, String)> {
    // Consume an earlier opt-in before trying, so a failed restore cannot prompt again.
    if path.try_exists()? {
        std::fs::remove_file(path)?;
    }
    let (session, bound) = tokio::time::timeout(Duration::from_secs(120), request)
        .await
        .context("shortcut request timed out")??;
    let (_, mut fields) = bound
        .into_iter()
        .find(|(id, _)| id == ID)
        .context("desktop did not bind the shortcut")?;
    let trigger = String::try_from(
        fields
            .remove("trigger_description")
            .context("desktop reported no key")?,
    )?;
    anyhow::ensure!(!trigger.trim().is_empty(), "desktop reported no key");
    portal::save(path, ID).context("could not save shortcut preference")?;
    Ok((session, trigger))
}

async fn enable<F: Future<Output = String> + Send + 'static>(
    path: &Path,
    slot: &mut Option<Binding>,
    dispatch: impl Fn(Command) -> F + Send + 'static,
) -> Result<String> {
    if let Some(active) = slot.as_ref().filter(|b| !b.task.is_finished()) {
        return Ok(active.trigger.clone());
    }
    let (listener, trigger) = bind_at(path, connect()).await?;
    *slot = Some(Binding {
        trigger: trigger.clone(),
        task: tokio::spawn(listener.listen(dispatch)),
    });
    Ok(trigger)
}

fn unavailable(e: anyhow::Error) -> String {
    format!("hold-to-talk unavailable ({e}), use parlactl toggle")
}

pub fn restore<F: Future<Output = String> + Send + 'static>(dispatch: impl Fn(Command) -> F + Send + 'static) -> Slot {
    let binding = Slot::default();
    if let Ok(dir) = portal::state_dir() {
        let path = dir.join(ID);
        if path.is_file() {
            let mut slot = binding.clone().try_lock_owned().expect("new shortcut slot");
            tokio::spawn(async move {
                if let Err(e) = enable(&path, &mut slot, dispatch).await {
                    eprintln!("parlad: {}", unavailable(e));
                }
            });
        }
    }
    binding
}

pub async fn bind<F: Future<Output = String> + Send + 'static>(
    binding: &Slot,
    dispatch: impl Fn(Command) -> F + Send + 'static,
) -> String {
    let Ok(mut slot) = binding.try_lock() else {
        return "error: shortcut request in progress, try again shortly".into();
    };
    let result = match portal::state_dir() {
        Ok(dir) => enable(&dir.join(ID), &mut slot, dispatch).await,
        Err(e) => Err(e),
    };
    match result {
        Ok(trigger) => format!("Hold {trigger} to dictate"),
        Err(e) => format!("error: {}", unavailable(e)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_first_press_and_matching_release_control_a_take() {
        let mut hold = Hold::default();
        let mut signal = |session, id, member| hold.signal("/ours", session, id, member);
        for (member, expected) in [("Activated", Command::Start), ("Deactivated", Command::Stop)] {
            assert_eq!(signal("/other", ID, member), None);
            assert_eq!(signal("/ours", "other", member), None);
            assert_eq!(signal("/ours", ID, member), Some(expected));
            for _ in 0..14 {
                assert_eq!(signal("/ours", ID, member), None);
            }
        }
        assert_eq!(hold.closed(), None);
    }

    #[test]
    fn losing_the_session_cancels_only_an_outstanding_hold() {
        let mut hold = Hold::default();
        assert_eq!(hold.signal("/ours", "/ours", ID, "Deactivated"), None);
        assert_eq!(hold.closed(), None);
        let mut hold = Hold::default();
        assert_eq!(hold.signal("/ours", "/ours", ID, "Activated"), Some(Command::Start));
        assert_eq!(hold.closed(), Some(Command::Cancel));
    }

    #[tokio::test]
    async fn only_a_bound_key_is_restored_and_a_failed_restore_clears_it() {
        let dir = std::env::temp_dir().join(format!("parla-shortcut-{}", std::process::id()));
        let path = dir.join(ID);
        let key = |id: &str, name: &'static str| {
            let trigger = OwnedValue::from(zbus::zvariant::Str::from(name));
            (id.to_owned(), HashMap::from([("trigger_description".into(), trigger)]))
        };
        for bound in [vec![], vec![key("other", "F9")], vec![key(ID, "")]] {
            let err = bind_at(&path, async { Ok(((), bound)) }).await.unwrap_err();
            assert!(unavailable(err).contains("parlactl toggle"));
            assert!(!path.exists());
        }
        let (_, trigger) = bind_at(&path, async { Ok(((), vec![key(ID, "Ctrl+F9")])) })
            .await
            .unwrap();
        assert_eq!(trigger, "Ctrl+F9");
        assert!(path.is_file());
        assert!(bind_at::<()>(&path, async { anyhow::bail!("no service") })
            .await
            .is_err());
        assert!(!path.exists());
        std::fs::remove_dir(dir).unwrap();
    }
}

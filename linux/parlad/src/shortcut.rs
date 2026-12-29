use crate::portal::{self, DESKTOP, ROOT};
use crate::session::Command;
use anyhow::{Context, Result};
use std::collections::HashMap;
use std::future::{poll_fn, Future};
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::{watch, Mutex};
use tokio::task::JoinHandle;
use zbus::export::futures_core::Stream;
use zbus::proxy::{OwnerChangedStream, SignalStream};
use zbus::zvariant::{ObjectPath, OwnedObjectPath, OwnedValue, Value};
use zbus::{Connection, Message, Proxy};

const APP: &str = "io.github.wannabeepolymath.parla";
const ID: &str = "hold-to-talk";
type Fields = HashMap<String, OwnedValue>;
type Shortcuts = Vec<(String, Fields)>;
// None while the user has no key assigned in the desktop's settings.
type Key = watch::Sender<Option<String>>;

struct Listener {
    session: OwnedObjectPath,
    signals: SignalStream<'static>,
    closed: SignalStream<'static>,
    owner: OwnerChangedStream<'static>,
}

async fn connect(restore: bool) -> Result<(Listener, Shortcuts)> {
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
    let options = |token| HashMap::from([("handle_token", Value::from(token))]);
    let reported = |mut reply: Fields| -> Result<Shortcuts> {
        let shortcuts = reply.remove("shortcuts").map(Shortcuts::try_from).transpose()?;
        Ok(shortcuts.unwrap_or_default())
    };
    let mut bound = Shortcuts::new();
    if restore {
        let args = (&session, options("ListShortcuts"));
        bound = reported(portal::request(&remote, "ListShortcuts", args).await?)?;
    }
    // KDE opens Settings on every bind, so keep what the session already loaded.
    // That includes a cleared key: only parlactl bind-key may ask for another.
    if !bound.iter().any(|(id, _)| id == ID) {
        let shortcuts = vec![(
            ID,
            HashMap::from([
                ("description", Value::from("Hold to dictate")),
                ("preferred_trigger", Value::from("F9")),
            ]),
        )];
        let args = (&session, shortcuts, "", options("BindShortcuts"));
        bound = reported(portal::request(&remote, "BindShortcuts", args).await?)?;
    }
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

fn assigned_key(shortcuts: Shortcuts) -> Result<String> {
    let (_, mut fields) = shortcuts
        .into_iter()
        .find(|(id, _)| id == ID)
        .context("desktop did not bind the shortcut")?;
    let key = String::try_from(
        fields
            .remove("trigger_description")
            .context("desktop reported no key")?,
    )?;
    anyhow::ensure!(!key.trim().is_empty(), "desktop reported no key");
    Ok(key)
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

    fn receive(&mut self, ours: &str, msg: &Message, key: &Key, path: &Path) -> Option<Command> {
        let header = msg.header();
        let member = header.member()?.as_str();
        let body = msg.body();
        if member != "ShortcutsChanged" {
            let (session, id, _, _) = body.deserialize::<(ObjectPath, &str, u64, Fields)>().ok()?;
            let bound = key.borrow().is_some();
            return bound.then(|| self.signal(ours, session.as_str(), id, member))?;
        }
        let (session, shortcuts) = body.deserialize::<(ObjectPath, Shortcuts)>().ok()?;
        let new = assigned_key(shortcuts).ok();
        // GNOME also reports the unchanged key after every bind.
        if session.as_str() != ours || *key.borrow() == new {
            return None;
        }
        let saved = match new {
            Some(_) => portal::save(path, ID),
            None => std::fs::remove_file(path),
        };
        key.send_replace(new);
        if let Err(e) = saved {
            eprintln!("parlad: could not update shortcut preference: {e}");
        }
        // The old key's release may never arrive, or arrive late.
        std::mem::take(self).closed()
    }

    fn closed(self) -> Option<Command> {
        self.down.then_some(Command::Cancel)
    }
}

async fn next<S: Stream + Unpin>(stream: &mut S) -> Option<S::Item> {
    poll_fn(|cx| Pin::new(&mut *stream).poll_next(cx)).await
}

impl Listener {
    async fn listen<F: Future<Output = String>>(mut self, key: Key, path: PathBuf, dispatch: impl Fn(Command) -> F) {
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
            if let Some(cmd) = hold.receive(self.session.as_str(), &msg, &key, &path) {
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
    key: watch::Receiver<Option<String>>,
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
    let key = assigned_key(bound)?;
    portal::save(path, ID).context("could not save shortcut preference")?;
    Ok((session, key))
}

async fn enable<F: Future<Output = String> + Send + 'static>(
    path: &Path,
    slot: &mut Option<Binding>,
    restore: bool,
    dispatch: impl Fn(Command) -> F + Send + 'static,
) -> Result<String> {
    if let Some(active) = slot.as_ref().filter(|b| !b.task.is_finished()) {
        // The listener picks up a new key, so a second session is never needed.
        let key = active.key.borrow().clone();
        return key.context("no key set, choose one for Parla in your desktop settings");
    }
    let (listener, key) = bind_at(path, connect(restore)).await?;
    let (sender, receiver) = watch::channel(Some(key.clone()));
    *slot = Some(Binding {
        key: receiver,
        task: tokio::spawn(listener.listen(sender, path.to_owned(), dispatch)),
    });
    Ok(key)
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
                if let Err(e) = enable(&path, &mut slot, true, dispatch).await {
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
        Ok(dir) => enable(&dir.join(ID), &mut slot, false, dispatch).await,
        Err(e) => Err(e),
    };
    match result {
        // GNOME describes the key as "Press F9".
        Ok(key) => format!("Hold {} to dictate", key.strip_prefix("Press ").unwrap_or(&key)),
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

    fn key(id: &str, name: &'static str) -> (String, Fields) {
        let trigger = OwnedValue::from(zbus::zvariant::Str::from(name));
        (id.to_owned(), HashMap::from([("trigger_description".into(), trigger)]))
    }

    #[test]
    fn a_changed_or_cleared_key_ends_the_hold_and_only_an_assigned_key_starts_one() {
        let dir = std::env::temp_dir().join(format!("parla-shortcut-change-{}", std::process::id()));
        let path = dir.join(ID);
        portal::save(&path, ID).unwrap();
        let current = watch::Sender::new(Some("F9".to_owned()));
        let signal = |member| Message::signal(ROOT, "org.freedesktop.portal.GlobalShortcuts", member).unwrap();
        let session = |path| ObjectPath::try_from(path).unwrap();
        let mut hold = Hold::default();
        let edge = |hold: &mut Hold, member| {
            let msg = signal(member)
                .build(&(session("/ours"), ID, 0u64, Fields::new()))
                .unwrap();
            hold.receive("/ours", &msg, &current, &path)
        };
        let change = |hold: &mut Hold, from, shortcuts: Shortcuts| {
            let msg = signal("ShortcutsChanged").build(&(session(from), shortcuts)).unwrap();
            hold.receive("/ours", &msg, &current, &path)
        };
        for expected in [Some("F10"), None] {
            let shortcuts = || expected.map(|name| key(ID, name)).into_iter().collect();
            assert_eq!(edge(&mut hold, "Activated"), Some(Command::Start));
            let same = current.borrow().clone();
            assert_eq!(change(&mut hold, "/other", shortcuts()), None);
            assert_eq!(*current.borrow(), same);
            assert_eq!(change(&mut hold, "/ours", shortcuts()), Some(Command::Cancel));
            assert_eq!(current.borrow().as_deref(), expected);
            assert_eq!(path.exists(), expected.is_some());
            assert_eq!(edge(&mut hold, "Deactivated"), None);
            assert_eq!(change(&mut hold, "/ours", shortcuts()), None);
        }
        assert_eq!(edge(&mut hold, "Activated"), None);
        assert_eq!(change(&mut hold, "/ours", vec![key(ID, "Press F11")]), None);
        assert!(path.is_file());
        assert_eq!(edge(&mut hold, "Activated"), Some(Command::Start));
        assert_eq!(edge(&mut hold, "Deactivated"), Some(Command::Stop));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn only_a_bound_key_is_restored_and_a_failed_restore_clears_it() {
        let dir = std::env::temp_dir().join(format!("parla-shortcut-{}", std::process::id()));
        let path = dir.join(ID);
        let no_key = vec![(ID.to_owned(), Fields::new())];
        for bound in [
            vec![],
            no_key,
            vec![key("other", "F9")],
            vec![key(ID, "")],
            vec![key(ID, " ")],
        ] {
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

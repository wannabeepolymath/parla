use anyhow::{ensure, Context, Result};
use parla_core::config::PasteKeys;
use std::collections::HashMap;
use std::fs;
use std::future::poll_fn;
use std::io::{ErrorKind, Write};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::task::{Context as TaskContext, Waker};
use std::time::Duration;
use tokio::time::timeout;
use zbus::export::{futures_core::Stream, serde::Serialize};
use zbus::proxy::SignalStream;
use zbus::zvariant::{DynamicType, OwnedObjectPath, OwnedValue, Value};
use zbus::{Connection, Proxy};

pub const DESKTOP: &str = "org.freedesktop.portal.Desktop";
pub const ROOT: &str = "/org/freedesktop/portal/desktop";
const KDE5: &str = "kde5-no-token";

pub struct Keyboard {
    remote: Proxy<'static>,
    session: OwnedObjectPath,
    closed: SignalStream<'static>,
}

impl Keyboard {
    // Closed is a single signal. Retire the session as soon as we consume it,
    // even if a subsequent copy or request for renewed permission fails.
    pub fn active(slot: &mut Option<Self>) -> Option<&Self> {
        slot.take_if(|keyboard| {
            Pin::new(&mut keyboard.closed)
                .poll_next(&mut TaskContext::from_waker(Waker::noop()))
                .is_ready()
        });
        slot.as_ref()
    }

    pub async fn paste(&self, keys: PasteKeys) -> Result<()> {
        chord(keys, |key, state| async move {
            let args = (
                &self.session,
                HashMap::<&'static str, Value<'static>>::new(),
                key,
                state,
            );
            let call = self.remote.call::<_, _, ()>("NotifyKeyboardKeysym", &args);
            timeout(Duration::from_secs(2), call).await??;
            Ok(())
        })
        .await
    }
}

async fn chord<F: std::future::Future<Output = Result<()>>>(
    keys: PasteKeys,
    mut send: impl FnMut(i32, u32) -> F,
) -> Result<()> {
    let sequence: &[i32] = match keys {
        PasteKeys::CtrlV => &[0xffe3, 0x76],
        PasteKeys::CtrlShiftV => &[0xffe3, 0xffe1, 0x76],
    };
    let mut result = Ok(());
    let mut attempted = 0;
    for &key in sequence {
        // A lost reply can mean the press already landed.
        attempted += 1;
        result = send(key, 1).await;
        if result.is_err() {
            break;
        }
    }
    for &key in sequence[..attempted].iter().rev() {
        result = result.and(send(key, 0).await);
    }
    result
}

// Subscribe before making the call. A fast backend can send Response before
// the method reply. Each grant has its own connection and one call per method.
pub async fn request(
    remote: &Proxy<'_>,
    method: &str,
    args: impl Serialize + DynamicType,
) -> Result<HashMap<String, OwnedValue>> {
    let bus = remote.connection();
    let sender = bus.unique_name().context("no bus name")?.as_str()[1..].replace('.', "_");
    let path = format!("{ROOT}/request/{sender}/{method}");
    let request = Proxy::new(bus, DESKTOP, path.as_str(), "org.freedesktop.portal.Request").await?;
    let mut responses = request.receive_signal("Response").await?;
    let handle: OwnedObjectPath = remote.call(method, &args).await?;
    ensure!(handle.as_str() == path, "unexpected portal request path");
    let reply = poll_fn(|cx| Pin::new(&mut responses).poll_next(cx))
        .await
        .context("portal disconnected")?;
    let (code, fields): (u32, HashMap<String, OwnedValue>) = reply.body().deserialize()?;
    ensure!(code == 0, "keyboard access cancelled or denied");
    Ok(fields)
}

pub async fn create_session(remote: &Proxy<'_>) -> Result<(OwnedObjectPath, SignalStream<'static>)> {
    let create = HashMap::from([
        ("handle_token", Value::from("CreateSession")),
        ("session_handle_token", Value::from("parla")),
    ]);
    let created = request(remote, "CreateSession", (create,)).await?;
    let handle = <&str>::try_from(created.get("session_handle").context("no portal session")?)?;
    let session = OwnedObjectPath::try_from(handle.to_owned())?;
    let proxy = Proxy::new(
        remote.connection(),
        DESKTOP,
        session.clone(),
        "org.freedesktop.portal.Session",
    )
    .await?;
    let closed = proxy.receive_signal("Closed").await?;
    Ok((session, closed))
}

async fn start(token: Option<&str>) -> Result<(Keyboard, Option<String>)> {
    let bus = Connection::session().await?;
    let remote = Proxy::new(&bus, DESKTOP, ROOT, "org.freedesktop.portal.RemoteDesktop").await?;
    let (session, closed) = create_session(&remote).await?;
    let mut options = HashMap::from([
        ("handle_token", Value::from("SelectDevices")),
        ("types", Value::from(1u32)),
        ("persist_mode", Value::from(2u32)),
    ]);
    if let Some(token) = token {
        options.insert("restore_token", Value::from(token));
    }
    request(&remote, "SelectDevices", (&session, options)).await?;
    let options = HashMap::from([("handle_token", Value::from("Start"))]);
    let granted = request(&remote, "Start", (&session, "", options)).await?;
    let token = keyboard_token(granted)?;
    Ok((
        Keyboard {
            remote,
            session,
            closed,
        },
        token,
    ))
}

fn keyboard_token(mut granted: HashMap<String, OwnedValue>) -> Result<Option<String>> {
    let devices = u32::try_from(granted.remove("devices").context("no devices granted")?)?;
    ensure!(devices & 1 != 0, "keyboard access denied");
    Ok(granted.remove("restore_token").map(String::try_from).transpose()?)
}

pub fn state_dir() -> Result<PathBuf> {
    let base = std::env::var_os("XDG_STATE_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".local/state")))
        .context("missing state directory")?;
    Ok(base.join("parla"))
}

pub async fn grant(restore: bool) -> Result<Option<Keyboard>> {
    let kde5 = std::env::var("KDE_SESSION_VERSION").as_deref() == Ok("5");
    grant_at(&state_dir()?.join("paste-token"), restore, kde5, start).await
}

async fn grant_at<T>(
    path: &Path,
    restore: bool,
    kde5: bool,
    start: impl AsyncFnOnce(Option<&str>) -> Result<(T, Option<String>)>,
) -> Result<Option<T>> {
    let saved = if restore {
        let saved = match fs::read_to_string(path) {
            Ok(s) => s,
            Err(e) if e.kind() == ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(e.into()),
        };
        // Tokens are single use. Consume before Start so cancellation, timeout
        // and a failed replacement cannot prompt again on the next login.
        fs::remove_file(path)?;
        if saved.is_empty() || (saved == KDE5 && !kde5) {
            return Ok(None);
        }
        Some(saved)
    } else {
        // A fresh permission request supersedes any earlier grant, even if
        // the user cancels it. Do not ask again at the next login.
        if let Err(e) = fs::remove_file(path) {
            if e.kind() != ErrorKind::NotFound {
                return Err(e.into());
            }
        }
        None
    };
    let token = saved.as_deref().filter(|s| *s != KDE5);
    let (keyboard, next) = timeout(Duration::from_secs(120), start(token))
        .await
        .context("keyboard permission timed out")??;
    if let Some(value) = next.as_deref().or(kde5.then_some(KDE5)) {
        save(path, value).context("could not save paste permission")?;
    }
    Ok(Some(keyboard))
}

pub fn save(path: &Path, token: &str) -> std::io::Result<()> {
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(path.parent().expect("token parent"))?;
    let tmp = path.with_extension(format!("tmp-{}", std::process::id()));
    let mut file = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&tmp)?;
    if let Err(e) = file.write_all(token.as_bytes()).and_then(|_| fs::rename(&tmp, path)) {
        let _ = fs::remove_file(tmp);
        return Err(e);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn a_session_needs_keyboard_access_even_when_start_succeeds() {
        let devices = |mask: u32| HashMap::from([("devices".into(), OwnedValue::from(mask))]);
        assert!(keyboard_token(HashMap::new()).is_err());
        assert!(keyboard_token(devices(2)).is_err());
        assert_eq!(keyboard_token(devices(1)).unwrap(), None);
    }

    #[tokio::test]
    async fn every_attempted_press_gets_a_release_even_after_an_error() {
        for (keys, expected) in [
            (PasteKeys::CtrlV, vec![0xffe3, 0x76]),
            (PasteKeys::CtrlShiftV, vec![0xffe3, 0xffe1, 0x76]),
        ] {
            for fail_at in 0..=expected.len() * 2 {
                let events = std::cell::RefCell::new(vec![]);
                let result = chord(keys, |key, state| {
                    let events = &events;
                    async move {
                        let mut events = events.borrow_mut();
                        events.push((key, state));
                        ensure!(events.len() != fail_at);
                        Ok(())
                    }
                })
                .await;
                assert_eq!(result.is_ok(), fail_at == 0);
                let pressed = if fail_at == 0 {
                    &expected[..]
                } else {
                    &expected[..fail_at.min(expected.len())]
                };
                let sequence = pressed
                    .iter()
                    .map(|&k| (k, 1))
                    .chain(pressed.iter().rev().map(|&k| (k, 0)));
                assert_eq!(events.into_inner(), sequence.collect::<Vec<_>>());
            }
        }
    }

    #[tokio::test]
    async fn explicit_grant_replaces_or_clears_prior_permission() {
        let dir = std::env::temp_dir().join(format!("parla-explicit-{}", std::process::id()));
        let path = dir.join("paste-token");
        save(&path, "old-token").unwrap();
        grant_at(&path, false, false, async |_| Ok(((), Some("new-token".into()))))
            .await
            .unwrap();
        assert_eq!(fs::read_to_string(&path).unwrap(), "new-token");
        for kde in [false, true] {
            if kde {
                save(&path, KDE5).unwrap();
            }
            assert!(grant_at::<()>(&path, false, kde, async |_| anyhow::bail!("denied"))
                .await
                .is_err());
            assert!(!path.exists());
        }
        fs::remove_dir(dir).unwrap();
    }

    #[tokio::test]
    async fn restore_rotates_the_private_token_and_denial_stops_further_attempts() {
        let dir = std::env::temp_dir().join(format!("parla-grant-{}", std::process::id()));
        let path = dir.join("paste-token");
        let read = || {
            assert_eq!(path.metadata().unwrap().permissions().mode() & 0o777, 0o600);
            fs::read_to_string(&path).unwrap()
        };
        grant_at(&path, false, false, async |token| {
            assert!(token.is_none());
            Ok(((), Some("first-token".into())))
        })
        .await
        .unwrap();
        assert_eq!(read(), "first-token");
        grant_at(&path, true, false, async |token| {
            assert_eq!(token, Some("first-token"));
            Ok(((), Some("next-token".into())))
        })
        .await
        .unwrap();
        assert_eq!(read(), "next-token");
        for kde in [false, true] {
            if kde {
                grant_at(&path, false, kde, async |_| Ok(((), None))).await.unwrap();
                assert_eq!(read(), KDE5);
                grant_at(&path, true, kde, async |token| {
                    assert!(token.is_none());
                    Ok(((), None))
                })
                .await
                .unwrap();
                assert_eq!(read(), KDE5);
            }
            let denied = grant_at::<()>(&path, true, kde, async |token| {
                assert_eq!(token, (!kde).then_some("next-token"));
                anyhow::bail!("denied")
            })
            .await;
            assert!(denied.is_err());
            assert!(!path.exists());
            let skipped = grant_at::<()>(&path, true, kde, async |_| panic!("asked again"))
                .await
                .unwrap();
            assert_eq!(skipped, None);
        }
        // Declining "Remember" on GNOME is not permission to ask at login.
        grant_at(&path, false, false, async |_| Ok(((), None))).await.unwrap();
        assert!(!path.exists());
        save(&path, KDE5).unwrap();
        grant_at::<()>(&path, true, false, async |_| panic!("changed desktops"))
            .await
            .unwrap();
        fs::remove_dir(dir).unwrap();
    }
}

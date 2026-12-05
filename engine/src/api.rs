//! The backend's REST API (`backend/api-files/openapi.yaml`) and its URLs.

use std::collections::HashMap;
use std::sync::Arc;

use parking_lot::Mutex;
use reqwest::{Method, StatusCode};
use serde::de::DeserializeOwned;
use serde::Deserialize;
use url::Url;

use crate::EngineError;

/// The signed-in user.
#[derive(Debug, Clone, Deserialize, uniffi::Record)]
pub struct Profile {
    pub id: String,
    pub first_name: String,
    pub last_name: String,
    pub email: String,
    #[serde(default)]
    pub avatar_url: String,
}

/// The device this engine runs on, as the server is told on connecting: an
/// iPhone app's connection doesn't put its user at their computer.
const DEVICE: &str = if cfg!(target_os = "ios") {
    "iphone"
} else {
    "mac"
};

/// Where a teammate is, as far as a call goes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, uniffi::Enum)]
pub enum Presence {
    /// At their computer.
    Online,
    /// Their computer's on, but they haven't touched it for a while. A call
    /// still rings it, and their iPhone.
    Away,
    /// Not at their computer, but signed in on their iPhone: a call rings it,
    /// the app open or not.
    Mobile,
    /// Nowhere a call reaches.
    #[default]
    Offline,
}

/// Someone on the user's team.
#[derive(Debug, Clone, Deserialize, uniffi::Record)]
#[serde(from = "TeammateWire")]
pub struct Teammate {
    pub id: String,
    pub first_name: String,
    pub last_name: String,
    /// What the iPhone's Phone app knows them by: a call with this address
    /// shows as theirs in the user's contacts.
    pub email: String,
    pub avatar_url: String,
    pub presence: Presence,
    /// While `Away`: since when, in Unix seconds, if known.
    pub away_since: Option<i64>,
    /// Connected to the server from any device: an invite into a call
    /// reaches them (it doesn't wake a phone).
    pub is_active: bool,
    /// In a call: the others in it, by user id (us among them, if it's ours).
    pub call_peer_ids: Vec<String>,
    /// In a call in one of the team's rooms: its name.
    pub call_room: Option<String>,
}

/// A teammate as the server sends them.
#[derive(Deserialize)]
struct TeammateWire {
    id: String,
    first_name: String,
    last_name: String,
    #[serde(default)]
    email: String,
    #[serde(default)]
    avatar_url: Option<String>,
    #[serde(default)]
    is_active: bool,
    #[serde(default)]
    is_idle: bool,
    #[serde(default)]
    on_phone: bool,
    /// "active", "away" or "offline"; absent from servers before 1.4.0-beta.6.
    #[serde(default)]
    desktop: Option<String>,
    #[serde(default)]
    away_since: Option<i64>,
    #[serde(default)]
    phone: bool,
}

impl From<TeammateWire> for Teammate {
    fn from(wire: TeammateWire) -> Self {
        let presence = match wire.desktop.as_deref() {
            Some("active") => Presence::Online,
            Some("away") => Presence::Away,
            Some(_) if wire.phone => Presence::Mobile,
            Some(_) => Presence::Offline,
            // An older server: any connection counted as being online.
            None if wire.is_active && wire.is_idle => Presence::Away,
            None if wire.is_active => Presence::Online,
            None if wire.on_phone => Presence::Mobile,
            None => Presence::Offline,
        };
        Self {
            id: wire.id,
            first_name: wire.first_name,
            last_name: wire.last_name,
            email: wire.email,
            avatar_url: wire.avatar_url.unwrap_or_default(),
            presence,
            away_since: wire
                .away_since
                .filter(|&since| presence == Presence::Away && since > 0),
            is_active: wire.is_active,
            call_peer_ids: Vec::new(),
            call_room: None,
        }
    }
}

/// Someone's call, as the server sees it: who else is in it.
#[derive(Debug, Clone, Default, Deserialize)]
pub(crate) struct CallPresence {
    #[serde(default, rename = "peerIds")]
    pub(crate) peer_ids: Vec<String>,
    #[serde(default, rename = "roomName")]
    pub(crate) room_name: Option<String>,
}

/// The LiveKit tokens for joining a call.
#[derive(Debug, Clone, Deserialize)]
pub(crate) struct CallTokens {
    #[serde(rename = "audioToken")]
    pub(crate) audio_token: String,
    #[serde(default, rename = "videoToken")]
    pub(crate) video_token: String,
    /// The other side's user id.
    #[serde(default)]
    pub(crate) participant: String,
    /// The team's room the call is in, if it's in one.
    #[serde(default)]
    pub(crate) room: Option<RoomInfo>,
}

/// One of the team's rooms, as the server lists it.
#[derive(Debug, Clone, PartialEq, Deserialize)]
pub(crate) struct RoomInfo {
    pub(crate) id: String,
    pub(crate) name: String,
}

#[derive(Clone)]
pub(crate) struct Api {
    inner: Arc<ApiInner>,
}

struct ApiInner {
    /// `https://host/`, without a path.
    base: Url,
    http: reqwest::Client,
    token: Mutex<Option<String>>,
    livekit_url: Mutex<Option<String>>,
    /// The signed-in user's id, once known.
    user_id: Mutex<Option<String>>,
}

impl Api {
    /// `server` is the backend's host as the desktop app's settings take it
    /// (`hopp.example.com`), or a full `https://` URL.
    pub(crate) fn new(server: &str) -> Result<Self, EngineError> {
        let base = parse_server(server)?;
        let http = reqwest::Client::builder()
            .user_agent(concat!("HoppEngine/", env!("CARGO_PKG_VERSION")))
            // A server that takes the connection but never answers must not
            // leave the app waiting for good.
            .connect_timeout(std::time::Duration::from_secs(10))
            .timeout(std::time::Duration::from_secs(20))
            .build()
            .map_err(|e| EngineError::Network {
                message: e.to_string(),
            })?;
        Ok(Self {
            inner: Arc::new(ApiInner {
                base,
                http,
                token: Mutex::new(None),
                livekit_url: Mutex::new(None),
                user_id: Mutex::new(None),
            }),
        })
    }

    pub(crate) fn set_token(&self, token: Option<String>) {
        *self.inner.token.lock() = token;
        // Maybe someone else now.
        *self.inner.user_id.lock() = None;
    }

    pub(crate) fn token(&self) -> Option<String> {
        self.inner.token.lock().clone()
    }

    /// The web app's sign-in page for the mobile apps. Once signed in it
    /// navigates to `hopp:///authenticate?token=…`.
    pub(crate) fn login_url(&self) -> String {
        let mut url = self.inner.base.join("login-app").expect("static path");
        url.query_pairs_mut().append_pair("client", "mobile");
        url.into()
    }

    /// A room's page in the web app, where teammates without the app join.
    pub(crate) fn room_link(&self, room_id: &str) -> String {
        let mut url = self.inner.base.clone();
        url.path_segments_mut()
            .expect("http(s) base")
            .pop_if_empty()
            .extend(["room", room_id]);
        url.into()
    }

    /// The signaling WebSocket, authenticated with `token`.
    pub(crate) fn websocket_url(&self, token: &str) -> Url {
        let mut url = self
            .inner
            .base
            .join("api/auth/websocket")
            .expect("static path");
        let scheme = if url.scheme() == "http" { "ws" } else { "wss" };
        url.set_scheme(scheme)
            .expect("ws and wss are valid schemes");
        url.query_pairs_mut()
            .append_pair("token", token)
            .append_pair("device", DEVICE);
        url
    }

    pub(crate) async fn profile(&self) -> Result<Profile, EngineError> {
        let profile: Profile = self.get("api/auth/user").await?;
        *self.inner.user_id.lock() = Some(profile.id.clone());
        Ok(profile)
    }

    pub(crate) async fn user_id(&self) -> Result<String, EngineError> {
        if let Some(id) = self.inner.user_id.lock().clone() {
            return Ok(id);
        }
        Ok(self.profile().await?.id)
    }

    /// Who's in a call right now, by user id: the team and us.
    pub(crate) async fn calls_presence(
        &self,
    ) -> Result<HashMap<String, CallPresence>, EngineError> {
        #[derive(Deserialize)]
        struct Response {
            #[serde(default)]
            presence: HashMap<String, CallPresence>,
        }
        let Response { presence } = self.get("api/auth/calls/presence").await?;
        Ok(presence)
    }

    /// Joins `user_id`'s call. Our own takes it over from our other device.
    pub(crate) async fn join_call(&self, user_id: &str) -> Result<CallTokens, EngineError> {
        self.send(Method::POST, self.join_call_url(user_id)).await
    }

    fn join_call_url(&self, user_id: &str) -> Url {
        let mut url = self
            .inner
            .base
            .join("api/auth/call/join/")
            .expect("static path");
        url.path_segments_mut()
            .expect("an http url")
            .pop_if_empty()
            .push(user_id);
        url
    }

    pub(crate) async fn teammates(&self) -> Result<Vec<Teammate>, EngineError> {
        self.get("api/auth/teammates").await
    }

    pub(crate) async fn rooms(&self) -> Result<Vec<RoomInfo>, EngineError> {
        self.get("api/auth/rooms").await
    }

    /// Who's in each room, by room id.
    pub(crate) async fn rooms_presence(&self) -> Result<HashMap<String, Vec<String>>, EngineError> {
        #[derive(Deserialize)]
        struct Response {
            #[serde(default)]
            rooms: HashMap<String, Vec<String>>,
        }
        let Response { rooms } = self.get("api/auth/rooms/presence").await?;
        Ok(rooms)
    }

    /// The tokens for joining a room.
    pub(crate) async fn room_tokens(&self, room_id: &str) -> Result<CallTokens, EngineError> {
        self.send(Method::GET, self.room_url(room_id)).await
    }

    pub(crate) async fn create_room(&self, name: &str) -> Result<RoomInfo, EngineError> {
        let url = self.inner.base.join("api/auth/room").expect("static path");
        self.send_json(Method::POST, url, serde_json::json!({ "name": name }))
            .await
    }

    pub(crate) async fn rename_room(&self, room_id: &str, name: &str) -> Result<(), EngineError> {
        self.request(
            Method::PUT,
            self.room_url(room_id),
            Some(serde_json::json!({ "name": name })),
        )
        .await
        .map(drop)
    }

    pub(crate) async fn delete_room(&self, room_id: &str) -> Result<(), EngineError> {
        self.request(Method::DELETE, self.room_url(room_id), None)
            .await
            .map(drop)
    }

    pub(crate) async fn missed_calls(&self) -> Result<Vec<crate::MissedCall>, EngineError> {
        self.get("api/auth/missed-calls").await
    }

    /// Clears our missed calls from `caller_id`, or all, on all our apps.
    pub(crate) async fn clear_missed_calls(
        &self,
        caller_id: Option<&str>,
    ) -> Result<(), EngineError> {
        let mut url = self
            .inner
            .base
            .join("api/auth/missed-calls")
            .expect("static path");
        if let Some(caller_id) = caller_id {
            url.path_segments_mut()
                .expect("an http url")
                .push(caller_id);
        }
        self.request(Method::DELETE, url, None).await.map(drop)
    }

    /// Registers the iPhone's VoIP push token, so an incoming call wakes it.
    /// Whether the server sends pushes at all: it needs an APNs key.
    pub(crate) async fn save_push_token(
        &self,
        token: &str,
        sandbox: bool,
    ) -> Result<bool, EngineError> {
        let url = self
            .inner
            .base
            .join("api/auth/push-token")
            .expect("static path");
        let session = self.token().ok_or(EngineError::NotSignedIn)?;
        let response = self
            .request_as(
                &session,
                Method::PUT,
                url,
                Some(serde_json::json!({ "token": token, "sandbox": sandbox })),
            )
            .await?;
        #[derive(Deserialize)]
        struct Answer {
            enabled: bool,
        }
        // Servers before 1.4.0-beta.6 answer with nothing, and push.
        Ok(response
            .json::<Answer>()
            .await
            .map_or(true, |answer| answer.enabled))
    }

    /// Takes the phone's push token back from the server, as `session`: on
    /// signing out, once the engine has let go of the session itself.
    pub(crate) async fn delete_push_token(
        &self,
        token: &str,
        session: &str,
    ) -> Result<(), EngineError> {
        self.request_as(session, Method::DELETE, self.push_token_url(token), None)
            .await
            .map(drop)
    }

    fn push_token_url(&self, token: &str) -> Url {
        let mut url = self
            .inner
            .base
            .join("api/auth/push-token/")
            .expect("static path");
        url.path_segments_mut()
            .expect("an http url")
            .pop_if_empty()
            .push(token);
        url
    }

    fn room_url(&self, room_id: &str) -> Url {
        let mut url = self.inner.base.join("api/auth/room/").expect("static path");
        url.path_segments_mut()
            .expect("an http url")
            .pop_if_empty()
            .push(room_id);
        url
    }

    /// The LiveKit server calls connect to. Asked once per engine.
    pub(crate) async fn livekit_url(&self) -> Result<String, EngineError> {
        if let Some(url) = self.inner.livekit_url.lock().clone() {
            return Ok(url);
        }
        #[derive(Deserialize)]
        struct Response {
            url: String,
        }
        let Response { url } = self.get("api/auth/livekit/server-url").await?;
        *self.inner.livekit_url.lock() = Some(url.clone());
        Ok(url)
    }

    async fn get<T: DeserializeOwned>(&self, path: &str) -> Result<T, EngineError> {
        let url = self.inner.base.join(path).expect("static path");
        self.send(Method::GET, url).await
    }

    async fn send<T: DeserializeOwned>(&self, method: Method, url: Url) -> Result<T, EngineError> {
        let response = self.request(method, url, None).await?;
        response.json().await.map_err(network)
    }

    async fn send_json<T: DeserializeOwned>(
        &self,
        method: Method,
        url: Url,
        body: serde_json::Value,
    ) -> Result<T, EngineError> {
        let response = self.request(method, url, Some(body)).await?;
        response.json().await.map_err(network)
    }

    /// A successful response, or the error for the status it came with.
    async fn request(
        &self,
        method: Method,
        url: Url,
        body: Option<serde_json::Value>,
    ) -> Result<reqwest::Response, EngineError> {
        let token = self.token().ok_or(EngineError::NotSignedIn)?;
        self.request_as(&token, method, url, body).await
    }

    /// `request`, signed in as `token`.
    async fn request_as(
        &self,
        token: &str,
        method: Method,
        url: Url,
        body: Option<serde_json::Value>,
    ) -> Result<reqwest::Response, EngineError> {
        let mut request = self.inner.http.request(method, url).bearer_auth(token);
        if let Some(body) = body {
            request = request.json(&body);
        }
        let response = request.send().await.map_err(network)?;
        match response.status() {
            StatusCode::UNAUTHORIZED => Err(EngineError::SessionExpired),
            status if !status.is_success() => Err(EngineError::Server {
                status: status.as_u16(),
            }),
            _ => Ok(response),
        }
    }
}

fn network(e: reqwest::Error) -> EngineError {
    EngineError::Network {
        message: e.to_string(),
    }
}

fn parse_server(server: &str) -> Result<Url, EngineError> {
    let server = server.trim().trim_end_matches('/');
    let invalid = |message: String| EngineError::InvalidServer { message };
    if server.is_empty() {
        return Err(invalid("empty".into()));
    }
    let with_scheme = if server.contains("://") {
        server.to_owned()
    } else {
        format!("https://{server}")
    };
    let mut url = Url::parse(&with_scheme).map_err(|e| invalid(e.to_string()))?;
    if !matches!(url.scheme(), "https" | "http") || url.host().is_none() {
        return Err(invalid(server.to_owned()));
    }
    url.set_path("/");
    url.set_query(None);
    url.set_fragment(None);
    Ok(url)
}

/// The token in the sign-in page's `hopp:///authenticate?token=…` link.
pub(crate) fn token_from_callback(url: &str) -> Option<String> {
    let url = Url::parse(url).ok()?;
    if url.scheme() != "hopp" {
        return None;
    }
    url.query_pairs()
        .find(|(key, _)| key == "token")
        .map(|(_, value)| value.into_owned())
        .filter(|token| !token.is_empty())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn builds_urls_from_a_bare_host() {
        let api = Api::new("hopp.example.com").unwrap();
        assert_eq!(
            api.login_url(),
            "https://hopp.example.com/login-app?client=mobile"
        );
        assert_eq!(
            api.websocket_url("a b").as_str(),
            "wss://hopp.example.com/api/auth/websocket?token=a+b&device=mac"
        );
    }

    #[test]
    fn tells_the_desk_from_the_phone() {
        let parse = |json: serde_json::Value| -> Teammate { serde_json::from_value(json).unwrap() };
        let base = |extra: serde_json::Value| {
            let mut teammate = serde_json::json!({
                "id": "usr_1", "first_name": "Joost", "last_name": "", "avatar_url": null,
            });
            teammate
                .as_object_mut()
                .unwrap()
                .extend(extra.as_object().unwrap().clone());
            teammate
        };

        // A server that tells the desk from the phone.
        let joost = parse(base(serde_json::json!({
            "is_active": true, "desktop": "offline", "phone": true,
        })));
        assert_eq!(joost.presence, Presence::Mobile, "the iPhone app open");
        assert!(joost.is_active);
        assert_eq!(joost.email, "", "no address from the server");
        let joost = parse(base(serde_json::json!({ "email": "joost@example.com" })));
        assert_eq!(joost.email, "joost@example.com");
        let joost = parse(base(serde_json::json!({
            "is_active": true, "desktop": "away", "away_since": 1_700_000_000, "phone": true,
        })));
        assert_eq!(joost.presence, Presence::Away);
        assert_eq!(joost.away_since, Some(1_700_000_000));
        let joost = parse(base(serde_json::json!({ "desktop": "offline" })));
        assert_eq!(joost.presence, Presence::Offline);
        let joost = parse(base(serde_json::json!({
            "is_active": true, "desktop": "active", "away_since": 1_700_000_000,
        })));
        assert_eq!(joost.presence, Presence::Online);
        assert_eq!(joost.away_since, None);

        // An older one.
        let joost = parse(base(
            serde_json::json!({ "is_active": true, "is_idle": true }),
        ));
        assert_eq!(joost.presence, Presence::Away);
        let joost = parse(base(serde_json::json!({ "on_phone": true })));
        assert_eq!(joost.presence, Presence::Mobile);
        assert_eq!(
            parse(base(serde_json::json!({}))).presence,
            Presence::Offline
        );
    }

    #[test]
    fn accepts_full_urls_and_local_http() {
        let api = Api::new("http://localhost:1926/").unwrap();
        assert_eq!(
            api.websocket_url("t").as_str(),
            "ws://localhost:1926/api/auth/websocket?token=t&device=mac"
        );
        assert!(Api::new("").is_err());
        assert!(Api::new("ftp://example.com").is_err());
    }

    #[test]
    fn reads_the_token_from_the_callback() {
        assert_eq!(
            token_from_callback("hopp:///authenticate?token=abc.def"),
            Some("abc.def".into())
        );
        assert_eq!(token_from_callback("https://evil.example/?token=x"), None);
        assert_eq!(token_from_callback("hopp:///authenticate"), None);
    }

    #[test]
    fn joins_a_call_by_user_id() {
        let api = Api::new("hopp.example.com").unwrap();
        assert_eq!(
            api.join_call_url("usr_1").as_str(),
            "https://hopp.example.com/api/auth/call/join/usr_1"
        );
    }

    #[test]
    fn takes_back_a_push_token_by_its_url() {
        let api = Api::new("hopp.example.com").unwrap();
        assert_eq!(
            api.push_token_url("0a1b2c").as_str(),
            "https://hopp.example.com/api/auth/push-token/0a1b2c"
        );
    }

    #[test]
    fn builds_room_urls_and_reads_room_tokens() {
        let api = Api::new("hopp.example.com").unwrap();
        assert_eq!(
            api.room_url("6c1f").as_str(),
            "https://hopp.example.com/api/auth/room/6c1f"
        );
        assert_eq!(api.room_link("6c1f"), "https://hopp.example.com/room/6c1f");
        assert_eq!(
            Api::new("https://hopp.example.com/")
                .unwrap()
                .room_link("6c1f"),
            "https://hopp.example.com/room/6c1f"
        );
        let tokens: CallTokens = serde_json::from_str(
            r#"{"audioToken":"a","videoToken":"v","cameraToken":"c","participant":"usr_1","room":{"id":"6c1f","name":"Watercooler","user_id":"usr_9"}}"#,
        )
        .unwrap();
        assert_eq!(
            tokens.room,
            Some(RoomInfo {
                id: "6c1f".into(),
                name: "Watercooler".into()
            })
        );
    }

    #[test]
    fn reads_calls_presence() {
        let presence: HashMap<String, CallPresence> = serde_json::from_str(
            r#"{"usr_1":{"peerIds":["usr_2"]},"usr_3":{"peerIds":["usr_4","usr_5"],"roomName":"Watercooler"}}"#,
        )
        .unwrap();
        assert_eq!(presence["usr_1"].peer_ids, ["usr_2"]);
        assert_eq!(presence["usr_1"].room_name, None);
        assert_eq!(presence["usr_3"].room_name.as_deref(), Some("Watercooler"));
    }
}

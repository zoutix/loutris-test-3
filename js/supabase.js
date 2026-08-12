/* =====================================================================
   LOUTRIS — js/supabase.js
   Cloud persistence layer. The entire player state blob is synced to a
   single `profiles` row (jsonb) under an anonymous Supabase user, so a
   browser's save survives cache wipes and re-installs. localStorage stays
   the primary store and cache; Supabase is best-effort background sync.
   ===================================================================== */
(function (global) {
  "use strict";

  var cfg = global.LOUTRIS_SUPABASE || {};
  var configured = !!(
    cfg.url &&
    cfg.publishableKey &&
    global.supabase &&
    cfg.url.indexOf("PASTE") === -1
  );

  var sb = null;
  var userId = null;
  var state = configured ? "connecting" : "off"; // off | connecting | ready | error
  var dirty = false;
  var timer = null;
  var inited = false;
  var sessionListener = null;
  var lastError = null; // safe diagnostic code only

  function safeError(error, fallback) {
    var message = error && (error.code || error.message);
    var code = String(message || fallback || "CLOUD_ERROR").toUpperCase();
    if (code.indexOf("AUTH") !== -1 || code.indexOf("JWT") !== -1 || code.indexOf("SESSION") !== -1) return "AUTH_REQUIRED";
    if (code.indexOf("23505") !== -1 || code.indexOf("TAKEN") !== -1) return "CONFLICT";
    if (code.indexOf("NETWORK") !== -1 || code.indexOf("FETCH") !== -1) return "NETWORK_ERROR";
    return code.replace(/[^A-Z0-9_:-]/g, "_").slice(0, 64) || "CLOUD_ERROR";
  }

  function rpc(name, params, cb) {
    if (state !== "ready" || !sb || !userId) { if (cb) cb({ data: null, error: { code: "AUTH_REQUIRED" } }); return; }
    sb.rpc(name, params || {})
      .then(function (res) {
        if (res && res.error) lastError = safeError(res.error);
        if (cb) cb({ data: res && res.data, error: res && res.error ? { code: safeError(res.error) } : null });
      })
      .catch(function (error) {
        lastError = safeError(error);
        if (cb) cb({ data: null, error: { code: lastError } });
      });
  }

  function clearSessionState() {
    userId = null;
    dirty = false;
    if (timer) { clearTimeout(timer); timer = null; }
  }

  function init(cb) {
    if (!configured) { state = "off"; if (cb) cb(null); return; }
    if (inited && state === "ready") { if (cb) cb(userId); return; }
    inited = true;
    state = "connecting";
    try {
      sb = global.supabase.createClient(cfg.url, cfg.publishableKey);
      sb.auth.getSession()
        .then(function (res) {
          var u = res && res.data && res.data.session && res.data.session.user;
          if (u) {
            userId = u.id;
            state = "ready";
            if (dirty) schedule();
            if (cb) cb(userId);
          } else {
            clearSessionState();
            state = "ready";
            if (cb) cb(null);
          }
          if (!sessionListener && sb.auth.onAuthStateChange) {
            sessionListener = sb.auth.onAuthStateChange(function (event, session) {
              var next = session && session.user;
              if (!next || (userId && next.id !== userId)) clearSessionState();
              userId = next ? next.id : null;
              state = "ready";
              if (!next && global.Net && global.Net.stopPresence) global.Net.stopPresence();
            });
          }
        })
        .catch(function (error) { lastError = safeError(error, "SESSION_ERROR"); state = "error"; if (cb) cb(null); });
    } catch (e) {
      state = "error";
      if (cb) cb(null);
    }
  }

  // ---- email + password accounts (no guests) ----
  function signUp(email, password, cb) {
    if (state !== "ready" || !sb) { if (cb) cb({ ok: false, error: "Cloud not connected." }); return; }
    sb.auth.signUp({ email: email, password: password })
      .then(function (res) {
        if (res.error) { if (cb) cb({ ok: false, error: friendlyAuthError(res.error.message, "create") }); return; }
        var u = res.data && res.data.session && res.data.session.user;
        if (u) {
          userId = u.id;
          state = "ready";
          if (dirty) schedule();
          if (cb) cb({ ok: true, needsConfirm: false });
        } else {
          // email confirmation is on — the user must click the link first
          if (cb) cb({ ok: true, needsConfirm: true, email: email });
        }
      })
      .catch(function () { if (cb) cb({ ok: false, error: "Could not reach the server." }); });
  }

  function signIn(email, password, cb) {
    if (state !== "ready" || !sb) { if (cb) cb({ ok: false, error: "Cloud not connected." }); return; }
    sb.auth.signInWithPassword({ email: email, password: password })
      .then(function (res) {
        if (res.error) { if (cb) cb({ ok: false, error: friendlyAuthError(res.error.message, "login") }); return; }
        var u = res.data && res.data.session && res.data.session.user;
        if (!u) { if (cb) cb({ ok: false, error: "Could not start a session." }); return; }
        userId = u.id;
        state = "ready";
        if (dirty) schedule();
        if (cb) cb({ ok: true });
      })
      .catch(function () { if (cb) cb({ ok: false, error: "Could not reach the server." }); });
  }

  function signOut(cb) {
    clearSessionState();
    if (state !== "ready" || !sb) { if (cb) cb(); return; }
    sb.auth.signOut().then(function () { if (cb) cb(); }).catch(function () { if (cb) cb(); });
  }

  function isAuthed() { return !!userId; }

  function friendlyAuthError(msg, mode) {
    var m = String(msg || "").toLowerCase();
    if (m.indexOf("already registered") !== -1) return "That email is already registered — sign in instead.";
    if (m.indexOf("invalid login credentials") !== -1) return "Wrong email or password.";
    if (m.indexOf("not confirmed") !== -1) return "Email not confirmed yet — check your inbox.";
    if (m.indexOf("password") !== -1 && m.indexOf("length") !== -1) return "Password must be at least 6 characters.";
    return msg || "Something went wrong.";
  }

  // Pull only the cloud-owned snapshot. The answer, private match state,
  // wallet ledger, and authoritative progression never come from local data.
  function pull(cb) {
    if (state !== "ready" || !userId) { if (cb) cb(null); return; }
    sb.from("profiles")
      .select("id,username,display_name,avatar,country,team,elo,peak_elo,season_elo,season,wins,losses,draws,streak,best_streak,placement_done,xp,level,games_played,settings,updated_at")
      .eq("id", userId)
      .maybeSingle()
      .then(function (res) {
        if (res.error || !res.data) { if (cb) cb(null); return; }
        var row = res.data;
        if (cb) cb({
          _cloudSnapshot: true,
          _dbUpdatedAt: Date.parse(row.updated_at) || 0,
          authed: true,
          authMethod: "email",
          profile: { name: row.username || row.display_name || "PLAYER", avatar: row.avatar || "LX", country: row.country || null, team: row.team || null, level: row.level || 1, xp: row.xp || 0, totalXp: row.xp || 0 },
          ranked: { elo: row.elo || 0, peakElo: row.peak_elo || row.elo || 0, seasonElo: row.season_elo || row.elo || 0, season: row.season || 1, rankedPlayed: row.games_played || 0, rankedWins: row.wins || 0 },
          stats: { wins: row.wins || 0, losses: row.losses || 0, draws: row.draws || 0, currentStreak: row.streak || 0, bestStreak: row.best_streak || 0, matchesPlayed: row.games_played || 0 },
          settings: row.settings || {}
        });
      })
      .catch(function () { if (cb) cb(null); });
  }

  // Save only non-authoritative profile fields. Never send the local state
  // blob or client-derived progression back to Supabase.
  function push(stateBlob, cb) {
    if (state !== "ready" || !userId || !stateBlob) { if (cb) cb(false); return; }
    var prof = stateBlob.profile || {};
    var settings = stateBlob.settings || {};
    rpc("save_profile_settings", {
      p_username: String(prof.name || "").toUpperCase() || null,
      p_display_name: String(prof.name || "") || null,
      p_avatar: String(prof.avatar || "LX"),
      p_country: prof.country || null,
      p_settings: settings
    }, function (res) { if (cb) cb(!res.error); });
  }

  // Debounced autosave: called on every store save. Changes made while
  // still connecting are queued and flushed once the client is ready.
  function markDirty() {
    if (state === "off" || state === "error") return;
    dirty = true;
    if (state !== "ready") return;
    schedule();
  }

  function schedule() {
    if (timer) return;
    timer = setTimeout(flushNow, 1500);
  }

  function flushNow() {
    timer = null;
    if (dirty && state === "ready" && global.Store) {
      dirty = false;
      push(global.Store.get());
    }
  }

  function flush() {
    if (timer) { clearTimeout(timer); timer = null; }
    flushNow();
  }

  function isReady() { return state === "ready"; }
  function getState() { return state; }

  // ---- leaderboards — REAL cloud data via public views ----
  // view: "global" | "peak" | "wins" | "xp" | "season" | "country"
  // opts: { country: "US" } to filter player views by country.
  var LB_ORDER = {
    global: "elo", peak: "peak_elo", wins: "wins", xp: "xp",
    season: "season_elo", country: "total_elo"
  };
  function leaderboard(view, opts, cb) {
    if (typeof opts === "function") { cb = opts; opts = {}; }
    if (!LB_ORDER[view]) view = "global";
    if (state !== "ready" || !sb) { if (cb) cb(null); return; }
    var q = sb.from("leaderboard_" + view).select("*");
    if (opts && opts.country) q = q.eq("country", opts.country);
    q.order(LB_ORDER[view], { ascending: false })
      .limit(100)
      .then(function (res) {
        if (res.error || !res.data) { if (cb) cb(null); return; }
        var rows = [];
        res.data.forEach(function (r, i) {
          if (view === "country") {
            rows.push({ country: r.country || "?", players: r.players || 0, totalElo: r.total_elo || 0, topElo: r.top_elo || 0, avgElo: r.avg_elo || 0, pos: i + 1, me: false });
          } else {
            rows.push({
              name: (r.name || "?").toUpperCase(),
              avatar: r.avatar || "LX",
              country: r.country || null,
              elo: r.elo || 0,
              peakElo: r.peak_elo || 0,
              wins: r.wins || 0,
              xp: r.xp || 0,
              seasonElo: r.season_elo || 0,
              pos: i + 1,
              me: false
            });
          }
        });
        if (cb) cb(rows);
      })
      .catch(function () { if (cb) cb(null); });
  }

  // ---- my own standing inside any leaderboard view ----
  var LB_MY_COL = { global: "elo", peak: "peak_elo", wins: "wins", xp: "xp", season: "season_elo" };
  function myStanding(view, cb) {
    if (typeof view === "function") { cb = view; view = "global"; }
    if (state !== "ready" || !userId || !sb) { if (cb) cb(null); return; }
    var col = LB_MY_COL[view];
    if (!col) { if (cb) cb(null); return; }
    var emit = function (r) {
      return { name: (r.name || "?").toUpperCase(), avatar: r.avatar || "LX", country: r.country || null, elo: r.elo || 0, peakElo: r.peak_elo || 0, wins: r.wins || 0, xp: r.xp || 0, seasonElo: r.season_elo || 0, pos: r.pos, me: true };
    };
    sb.from("leaderboard_" + view)
      .select("*")
      .eq("id", userId)
      .maybeSingle()
      .then(function (res) {
        if (res.error || !res.data) { if (cb) cb(null); return; }
        var r = res.data;
        sb.from("leaderboard_" + view)
          .select("id", { count: "exact", head: true })
          .gt(col, r[col])
          .then(function (c) {
            r.pos = (c && c.count != null) ? c.count + 1 : null;
            if (cb) cb(emit(r));
          })
          .catch(function () { r.pos = null; if (cb) cb(emit(r)); });
      })
      .catch(function () { if (cb) cb(null); });
  }

  // ---- username availability (public usernames view) ----
  function isNameTaken(name, cb) {
    if (state !== "ready" || !sb) { if (cb) cb(false); return; }
    var upper = String(name || "").toUpperCase();
    if (!upper) { if (cb) cb(false); return; }
    sb.from("usernames")
      .select("username")
      .eq("username", upper)
      .maybeSingle()
      .then(function (res) { if (cb) cb(!!(res && res.data && res.data.username)); })
      .catch(function () { if (cb) cb(false); });
  }

  // ---- find any player by exact username (for friend requests) ----
  // cb({id, username, avatar, country, elo, wins, peakElo}) or null if not found.
  function findPlayer(username, cb) {
    if (state !== "ready" || !sb) { if (cb) cb(null); return; }
    var upper = String(username || "").toUpperCase();
    if (!upper) { if (cb) cb(null); return; }
    sb.from("usernames")
      .select("id, username, avatar, country, elo, wins, peak_elo")
      .eq("username", upper)
      .maybeSingle()
      .then(function (res) {
        if (res.error || !res.data || !res.data.username) { if (cb) cb(null); return; }
        var d = res.data;
        if (cb) cb({
          id: d.id,
          username: d.username,
          avatar: d.avatar || d.username.slice(0, 2),
          country: d.country || null,
          elo: d.elo || 0,
          wins: d.wins || 0,
          peakElo: d.peak_elo || 0
        });
      })
      .catch(function () { if (cb) cb(null); });
  }

  // ---- cloud friend requests (visible to both accounts) ----
  // target = findPlayer() result. Writes a pending row both sides can read.
  function sendFriendRequestCloud(target, cb) {
    if (!target || !target.id) { if (cb) cb(false); return; }
    rpc("send_friend_request", { p_to_id: target.id }, function (res) { if (cb) cb(!!(res.data && res.data.ok) && !res.error); });
  }

  // All requests involving me: [{id, incoming, name, otherId, elo, avatar, status}]
  function listFriendRequests(cb) {
    if (state !== "ready" || !userId || !sb) { if (cb) cb(null); return; }
    sb.from("friend_requests")
      .select("*")
      .or("from_id.eq." + userId + ",to_id.eq." + userId)
      .then(function (res) {
        if (res.error || !res.data) { if (cb) cb(null); return; }
        var rows = [];
        res.data.forEach(function (r) {
          var incoming = r.to_id === userId;
          rows.push({
            id: r.id,
            incoming: incoming,
            name: incoming ? r.from_name : r.to_name,
            otherId: incoming ? r.from_id : r.to_id,
            elo: incoming ? (r.from_elo || 0) : (r.to_elo || 0),
            avatar: incoming ? (r.from_avatar || r.from_name.slice(0, 2)) : (r.to_avatar || r.to_name.slice(0, 2)),
            status: r.status
          });
        });
        if (cb) cb(rows);
      })
      .catch(function () { if (cb) cb(null); });
  }

  function respondFriendRequest(id, accept, cb) {
    rpc("respond_friend_request", { p_request_id: id, p_accept: !!accept }, function (res) { if (cb) cb(!!(res.data && res.data.ok) && !res.error); });
  }

  function deleteFriendRequest(id, cb) {
    rpc("delete_friend_request", { p_request_id: id }, function (res) { if (cb) cb(!!(res.data && res.data.ok) && !res.error); });
  }
  function removeFriend(friendId, cb) {
    multiplayerRpc("remove_friend", { p_friend_id: friendId }, cb);
  }

  // ---- Blue vs Red team war totals (public view) ----
  // cb({blue:{elo,count}, red:{elo,count}}) or null on error.
  function teamStats(cb) {
    if (state !== "ready" || !sb) { if (cb) cb(null); return; }
    sb.from("team_stats")
      .select("team, players, total_elo")
      .then(function (res) {
        if (res.error || !res.data) { if (cb) cb(null); return; }
        var out = { blue: { elo: 0, count: 0 }, red: { elo: 0, count: 0 } };
        res.data.forEach(function (r) {
          var t = r.team === "red" ? "red" : "blue";
          out[t].elo = r.total_elo || 0;
          out[t].count = r.players || 0;
        });
        if (cb) cb(out);
      })
      .catch(function () { if (cb) cb(null); });
  }

  // ---- authoritative multiplayer RPCs ----
  function multiplayerRpc(name, params, cb) {
    rpc(name, params, function (res) {
      if (cb) cb(res.error ? null : res.data, res.error || null);
    });
  }

  function joinMatchmaking(mode, length, requestId, cb) {
    multiplayerRpc("join_matchmaking", { p_mode: mode, p_length: length || 5, p_request_id: requestId }, cb);
  }
  function cancelMatchmaking(requestId, cb) {
    multiplayerRpc("cancel_matchmaking", { p_request_id: requestId || null }, cb);
  }
  function queueStatus(requestId, cb) {
    if (typeof requestId === "function") { cb = requestId; requestId = null; }
    multiplayerRpc("get_queue_status", { p_request_id: requestId || null }, cb);
  }
  function getMatchState(matchId, cb) { multiplayerRpc("get_match_state", { p_match_id: matchId }, cb); }
  function submitGuess(matchId, actionId, expectedRound, expectedRow, word, cb) {
    multiplayerRpc("submit_guess", { p_match_id: matchId, p_action_id: actionId, p_expected_round: expectedRound, p_expected_row: expectedRow, p_guess: word }, cb);
  }
  function heartbeatMatch(matchId, connectionId, connectionGeneration, cb) {
    if (typeof connectionGeneration === "function") { cb = connectionGeneration; connectionGeneration = null; }
    multiplayerRpc("heartbeat_match", { p_match_id: matchId, p_connection_id: connectionId, p_connection_generation: connectionGeneration }, cb);
  }
  function markMatchDisconnected(matchId, connectionId, connectionGeneration, cb) {
    if (typeof connectionGeneration === "function") { cb = connectionGeneration; connectionGeneration = null; }
    multiplayerRpc("mark_match_disconnected", { p_match_id: matchId, p_connection_id: connectionId, p_connection_generation: connectionGeneration }, cb);
  }
  function setPresence(status, matchId, connectionId, connectionGeneration, cb) {
    if (typeof connectionGeneration === "function") { cb = connectionGeneration; connectionGeneration = null; }
    multiplayerRpc("set_presence", { p_state: status, p_match_id: matchId || null, p_connection_id: connectionId || null, p_connection_generation: connectionGeneration }, cb);
  }
  function forfeitOnlineMatch(matchId, actionId, cb) {
    multiplayerRpc("forfeit_match", { p_match_id: matchId, p_action_id: actionId }, cb);
  }
  function listMatchHistory(limit, offset, cb) {
    multiplayerRpc("list_match_history", { p_limit: limit || 50, p_offset: offset || 0 }, cb);
  }
  function sendMatchChallenge(targetId, mode, length, requestId, cb) {
    multiplayerRpc("send_match_challenge", { p_to_id: targetId, p_mode: mode || "casual", p_length: length || 5, p_request_id: requestId }, cb);
  }
  function respondMatchChallenge(challengeId, accept, cb) {
    multiplayerRpc("respond_match_challenge", { p_challenge_id: challengeId, p_accept: !!accept }, cb);
  }
  function cancelMatchChallenge(challengeId, cb) {
    multiplayerRpc("cancel_match_challenge", { p_challenge_id: challengeId }, cb);
  }
  function requestRematch(matchId, requestId, cb) {
    multiplayerRpc("request_rematch", { p_match_id: matchId, p_request_id: requestId }, cb);
  }
  function activeMatch(cb) {
    if (state !== "ready" || !userId || !sb) { if (cb) cb(null); return; }
    sb.from("match_players").select("match_id").eq("user_id", userId).eq("active", true).limit(1).maybeSingle()
      .then(function (res) { if (res.error || !res.data || !res.data.match_id) { if (cb) cb(null); return; } getMatchState(res.data.match_id, function (data) { if (cb) cb(data); }); })
      .catch(function () { if (cb) cb(null); });
  }
  function listFriends(cb) {
    if (state !== "ready" || !userId || !sb) { if (cb) cb(null); return; }
    sb.from("friends").select("friend_id").eq("user_id", userId)
      .then(function (res) {
        if (res.error || !res.data) { if (cb) cb(null); return; }
        var ids = res.data.map(function (row) { return row.friend_id; });
        if (!ids.length) { if (cb) cb([]); return; }
        sb.from("usernames").select("id,username,avatar,elo,team").in("id", ids)
          .then(function (players) {
            if (players.error || !players.data) { if (cb) cb(null); return; }
            sb.from("player_presence_public").select("user_id,state").in("user_id", ids)
              .then(function (presence) {
                var states = {};
                (presence.data || []).forEach(function (row) { states[row.user_id] = row.state; });
                if (cb) cb(players.data.map(function (p) { return { id: p.id, name: p.username || "PLAYER", avatar: p.avatar || "LX", elo: p.elo || 0, team: p.team || null, status: states[p.id] || "offline" }; }));
              }).catch(function () { if (cb) cb(players.data.map(function (p) { return { id: p.id, name: p.username || "PLAYER", avatar: p.avatar || "LX", elo: p.elo || 0, team: p.team || null, status: "offline" }; })); });
          }).catch(function () { if (cb) cb(null); });
      }).catch(function () { if (cb) cb(null); });
  }
  function onlineCount(cb) {
    if (state !== "ready" || !sb) { if (cb) cb(0); return; }
    sb.from("player_presence_public").select("user_id", { count: "exact", head: true }).then(function (res) { if (cb) cb(res.error ? 0 : (res.count || 0)); }).catch(function () { if (cb) cb(0); });
  }
  function subscribeMatch(matchId, onEvent, onStatus) {
    if (state !== "ready" || !sb || !matchId) { if (onStatus) onStatus("offline"); return function () {}; }
    var channel = sb.channel("loutris-match-" + matchId, { config: { broadcast: { self: false }, presence: { key: userId } } });
    channel.on("postgres_changes", { event: "INSERT", schema: "public", table: "match_events", filter: "match_id=eq." + matchId }, function (payload) { if (onEvent) onEvent(payload && payload.new); });
    channel.subscribe(function (status) { if (onStatus) onStatus(status); });
    return function () { try { sb.removeChannel(channel); } catch (e) {} };
  }
  function subscribeChallenges(onEvent, onStatus) {
    if (state !== "ready" || !sb || !userId) { if (onStatus) onStatus("offline"); return function () {}; }
    var channel = sb.channel("loutris-challenges-" + userId);
    channel.on("postgres_changes", { event: "INSERT", schema: "public", table: "match_challenges", filter: "to_id=eq." + userId }, function (payload) { if (onEvent) onEvent(payload && payload.new); });
    channel.on("postgres_changes", { event: "UPDATE", schema: "public", table: "match_challenges", filter: "to_id=eq." + userId }, function (payload) { if (onEvent) onEvent(payload && payload.new); });
    channel.subscribe(function (status) { if (onStatus) onStatus(status); });
    return function () { try { sb.removeChannel(channel); } catch (e) {} };
  }

  // ---- auth provider detection: "google" or null (email/offline) ----
  function provider(cb) {
    if (state !== "ready" || !sb) { if (cb) cb(null); return; }
    sb.auth.getSession()
      .then(function (res) {
        var u = res && res.data && res.data.session && res.data.session.user;
        if (!u) { if (cb) cb(null); return; }
        var prov = (u.app_metadata && u.app_metadata.provider) || "";
        if (prov === "google") { if (cb) cb("google"); return; }
        var ids = u.identities || [];
        for (var i = 0; i < ids.length; i++) {
          if (ids[i].provider === "google") { if (cb) cb("google"); return; }
        }
        if (cb) cb(null);
      })
      .catch(function () { if (cb) cb(null); });
  }

  if (global.window && global.window.addEventListener) {
    global.window.addEventListener("beforeunload", flush);
  }

  global.Supabase = {
    init: init,
    pull: pull,
    push: push,
    markDirty: markDirty,
    flush: flush,
    isReady: isReady,
    getState: getState,
    configured: configured,
    signUp: signUp,
    signIn: signIn,
    signOut: signOut,
    isAuthed: isAuthed,
    userId: function () { return userId; },
    leaderboard: leaderboard,
    myStanding: myStanding,
    teamStats: teamStats,
    isNameTaken: isNameTaken,
    findPlayer: findPlayer,
    sendFriendRequestCloud: sendFriendRequestCloud,
    listFriendRequests: listFriendRequests,
    respondFriendRequest: respondFriendRequest,
    deleteFriendRequest: deleteFriendRequest,
    removeFriend: removeFriend,
    provider: provider,
    saveProfileSettings: function (profile, settings, cb) {
      profile = profile || {};
      rpc("save_profile_settings", {
        p_username: String(profile.name || "").toUpperCase() || null,
        p_display_name: String(profile.name || "") || null,
        p_avatar: String(profile.avatar || "LX"),
        p_country: profile.country || null,
        p_settings: settings || {}
      }, function (res) { if (cb) cb(!res.error, res); });
    },
    getMatchState: getMatchState,
    joinMatchmaking: joinMatchmaking,
    cancelMatchmaking: cancelMatchmaking,
    queueStatus: queueStatus,
    submitGuess: submitGuess,
    heartbeatMatch: heartbeatMatch,
    markMatchDisconnected: markMatchDisconnected,
    setPresence: setPresence,
    forfeitOnlineMatch: forfeitOnlineMatch,
    activeMatch: activeMatch,
    listMatchHistory: listMatchHistory,
    listFriends: listFriends,
    sendMatchChallenge: sendMatchChallenge,
    respondMatchChallenge: respondMatchChallenge,
    cancelMatchChallenge: cancelMatchChallenge,
    requestRematch: requestRematch,
    onlineCount: onlineCount,
    subscribeMatch: subscribeMatch,
    subscribeChallenges: subscribeChallenges,
    lastError: function () { return lastError; }
  };
})(window);

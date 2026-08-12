/* Loutris online multiplayer coordinator. Supabase is the only online transport. */
(function (global) {
  "use strict";

  var handlers = {};
  var queueTimer = null;
  var presenceTimer = null;
  var activeQueue = null;
  var activeMatch = null;
  var matchUnsubscribe = null;
  var challengeUnsubscribe = null;
  var cachedOnline = 0;
  var connectionId = "conn-" + Math.random().toString(36).slice(2, 12);
  var matchConnectionGeneration = null;
  var matchConnectionMatchId = null;
  var presenceGeneration = null;
  var lastEvents = {};
  var inviteHandlers = [];
  var queueToken = 0;
  var matchSubscriptionToken = 0;
  var reconnectTimer = null;
  var reconnectDelay = 1000;

  function on(type, fn) {
    (handlers[type] = handlers[type] || []).push(fn);
    return function () { handlers[type] = (handlers[type] || []).filter(function (item) { return item !== fn; }); };
  }
  function emit(type, payload) {
    (handlers[type] || []).slice().forEach(function (fn) { try { fn(payload); } catch (e) {} });
  }
  function configured() { return !!(global.Supabase && Supabase.configured && Supabase.isReady() && Supabase.isAuthed()); }
  function uuid() {
    if (global.crypto && crypto.randomUUID) return crypto.randomUUID();
    return "xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx".replace(/[xy]/g, function (c) { var r = Math.random() * 16 | 0, v = c === "x" ? r : (r & 3 | 8); return v.toString(16); });
  }

  function clearPresenceTimer() {
    if (presenceTimer) clearInterval(presenceTimer);
    presenceTimer = null;
  }

  function clearReconnectTimer() {
    if (reconnectTimer) clearTimeout(reconnectTimer);
    reconnectTimer = null;
    reconnectDelay = 1000;
  }

  function applyConnectionResult(data, matchId) {
    if (!data || data.ok === false) {
      if (data && data.error === "STALE_CONNECTION" && matchId === matchConnectionMatchId) matchConnectionGeneration = null;
      return false;
    }
    if (matchId && data.connection_generation != null) {
      matchConnectionMatchId = matchId;
      matchConnectionGeneration = data.connection_generation;
    }
    if (!matchId && data.connection_generation != null) presenceGeneration = data.connection_generation;
    return true;
  }

  function heartbeatPresence(cb) {
    if (!configured() || (global.document && global.document.hidden)) return;
    var state = activeMatch ? "in_match" : activeQueue ? "searching" : "online";
    if (activeMatch) {
      var matchId = activeMatch.matchId;
      var generation = matchConnectionMatchId === matchId ? matchConnectionGeneration : null;
      Supabase.heartbeatMatch(matchId, connectionId, generation, function (data, error) {
        if (!error) applyConnectionResult(data, matchId);
        if (cb) cb(data, error);
      });
      return;
    }
    Supabase.setPresence(state, null, connectionId, presenceGeneration, function (data, error) {
      if (!error) applyConnectionResult(data, null);
      if (cb) cb(data, error);
    });
  }

  function startPresence() {
    clearPresenceTimer();
    if (!configured()) return;
    heartbeatPresence();
    presenceTimer = setInterval(heartbeatPresence, 15000);
    Supabase.onlineCount(function (count) { cachedOnline = count || 0; emit("presence", { online: cachedOnline }); });
    if (!challengeUnsubscribe) {
      challengeUnsubscribe = Supabase.subscribeChallenges(function (challenge) {
        if (!challenge || challenge.to_id !== (Supabase.userId && Supabase.userId())) return;
        inviteHandlers.slice().forEach(function (handler) { try { handler({ fromName: challenge.from_name || "A friend", challengeId: challenge.id, raw: challenge }); } catch (e) {} });
        emit("challenge", challenge);
      });
    }
  }

  function stopPresence() {
    clearPresenceTimer();
    clearReconnectTimer();
    if (challengeUnsubscribe) challengeUnsubscribe();
    challengeUnsubscribe = null;
    if (matchUnsubscribe) matchUnsubscribe();
    matchUnsubscribe = null;
    activeQueue = null;
    activeMatch = null;
    matchConnectionGeneration = null;
    matchConnectionMatchId = null;
    presenceGeneration = null;
    queueToken++;
    matchSubscriptionToken++;
  }

  function onlineCount() { return cachedOnline; }
  function refreshOnlineCount() { if (configured()) Supabase.onlineCount(function (count) { cachedOnline = count || 0; emit("presence", { online: cachedOnline }); }); }
  function clearQueueTimer() { if (queueTimer) clearInterval(queueTimer); queueTimer = null; }

  function findMe(summary) {
    var id = Supabase && Supabase.userId ? Supabase.userId() : null;
    var me = null, opponent = null;
    (summary.players || []).forEach(function (player) { if (player.user_id === id) me = player; else if (!opponent) opponent = player; });
    return { me: me, opponent: opponent };
  }

  function handleQueueResult(token, data, error, onMatch, onStatus) {
    if (!activeQueue || activeQueue.token !== token) return;
    if (error) { if (onStatus) onStatus({ state: "error", error: error.code || "MATCHMAKING_ERROR" }); return; }
    if (!data) { if (onStatus) onStatus({ state: "offline", error: "CLOUD_UNAVAILABLE" }); return; }
    var summary = data.match || data;
    if (summary.id) {
      clearQueueTimer();
      activeQueue = null;
      activeMatch = { matchId: summary.id };
      matchConnectionGeneration = null;
      matchConnectionMatchId = summary.id;
      var sides = findMe(summary);
      if (onStatus) onStatus({ state: "found", match: summary });
      if (onMatch) onMatch({ type: "pvp", matchId: summary.id, state: summary, opponent: sides.opponent, me: sides.me, ranked: !!summary.ranked });
      startPresence();
      return;
    }
    if (data.queued) {
      if (onStatus) onStatus({ state: "searching", range: data.search_range || 200, enqueuedAt: data.enqueued_at, queueId: data.queue_id });
      activeQueue = { token: token, requestId: activeQueue.requestId, queueId: data.queue_id, mode: data.mode, length: data.length };
    }
  }

  function findMatch(opts, onMatch, onStatus) {
    opts = opts || {};
    if (!configured()) { if (onStatus) onStatus({ state: "offline", error: "AUTH_REQUIRED" }); return function () {}; }
    var mode = opts.ranked ? "ranked" : "casual";
    var requestId = uuid();
    var token = ++queueToken;
    activeQueue = { token: token, requestId: requestId, mode: mode, length: opts.length || 5 };
    clearQueueTimer();
    function check() {
      if (!activeQueue || activeQueue.token !== token) return;
      Supabase.queueStatus(requestId, function (data, error) { handleQueueResult(token, data, error, onMatch, onStatus); });
    }
    Supabase.joinMatchmaking(mode, opts.length || 5, requestId, function (data, error) {
      if (!activeQueue || activeQueue.token !== token) return;
      handleQueueResult(token, data, error, onMatch, onStatus);
      if (data && data.queued && activeQueue && activeQueue.token === token) {
        clearQueueTimer();
        queueTimer = setInterval(check, 2000);
      }
    });
    startPresence();
    return function () { cancelMatchmaking(); };
  }

  function cancelMatchmaking(cb) {
    var queue = activeQueue;
    var token = ++queueToken;
    clearQueueTimer();
    activeQueue = null;
    if (!configured()) { if (cb) cb(false); return; }
    Supabase.cancelMatchmaking(queue && queue.requestId, function (data, error) {
      if (queueToken === token) startPresence();
      if (cb) cb(!error && (!data || data.ok !== false));
    });
  }

  function recoverActiveMatch(cb) {
    if (!configured()) { if (cb) cb(null); return; }
    Supabase.activeMatch(function (data) {
      if (!data || !data.match || !data.match.id) { if (cb) cb(null); return; }
      activeMatch = { matchId: data.match.id };
      matchConnectionGeneration = null;
      matchConnectionMatchId = data.match.id;
      Supabase.heartbeatMatch(data.match.id, connectionId, null, function (heartbeat, error) {
        if (!error) applyConnectionResult(heartbeat, data.match.id);
        if (cb) cb({ matchId: data.match.id, state: data.match, error: error || null });
        startPresence();
      });
    });
  }

  function scheduleMatchResubscribe(matchId, onEvent, onStatus, token) {
    if (reconnectTimer || token !== matchSubscriptionToken) return;
    reconnectTimer = setTimeout(function () {
      reconnectTimer = null;
      if (token !== matchSubscriptionToken || !activeMatch || activeMatch.matchId !== matchId) return;
      subscribeMatchInternal(matchId, onEvent, onStatus, token);
    }, reconnectDelay);
    reconnectDelay = Math.min(15000, reconnectDelay * 2);
  }

  function subscribeMatchInternal(matchId, onEvent, onStatus, token) {
    if (token !== matchSubscriptionToken) return;
    if (matchUnsubscribe) matchUnsubscribe();
    matchUnsubscribe = Supabase.subscribeMatch(matchId, function (event) {
      if (!event || token !== matchSubscriptionToken) return;
      var sequence = event.sequence_no;
      if (sequence != null) {
        if (lastEvents[matchId] != null && sequence <= lastEvents[matchId]) return;
        lastEvents[matchId] = sequence;
      }
      if (event.event_type === "presence") emit("match:presence", event.payload);
      if (onEvent) onEvent(event);
      emit("match:event", event);
    }, function (status) {
      if (onStatus) onStatus(status);
      if (status === "SUBSCRIBED") {
        reconnectDelay = 1000;
        clearReconnectTimer();
      } else if (status === "CHANNEL_ERROR" || status === "TIMED_OUT" || status === "CLOSED") {
        scheduleMatchResubscribe(matchId, onEvent, onStatus, token);
      }
    });
  }

  function subscribeMatch(matchId, onEvent, onStatus) {
    if (!configured()) { if (onStatus) onStatus("offline"); return function () {}; }
    if (lastEvents[matchId] == null) {
      var keys = Object.keys(lastEvents);
      if (keys.length > 12) delete lastEvents[keys[0]];
    }
    activeMatch = { matchId: matchId };
    if (matchConnectionMatchId !== matchId) {
      matchConnectionMatchId = matchId;
      matchConnectionGeneration = null;
    }
    var token = ++matchSubscriptionToken;
    clearReconnectTimer();
    subscribeMatchInternal(matchId, onEvent, onStatus, token);
    startPresence();
    return function () {
      if (token !== matchSubscriptionToken) return;
      matchSubscriptionToken++;
      clearReconnectTimer();
      if (matchUnsubscribe) matchUnsubscribe();
      matchUnsubscribe = null;
    };
  }

  function getMatchState(matchId, cb) { if (!configured()) { if (cb) cb(null, { code: "AUTH_REQUIRED" }); return; } Supabase.getMatchState(matchId, cb); }
  function submitGuess(matchId, actionId, expectedRound, expectedRow, word, cb) { Supabase.submitGuess(matchId, actionId, expectedRound, expectedRow, word, cb); }
  function forfeitMatch(matchId, cb) { Supabase.forfeitOnlineMatch(matchId, uuid(), cb); }
  function disconnectMatch(matchId, cb) {
    if (!configured()) { if (cb) cb(null, { code: "AUTH_REQUIRED" }); return; }
    var generation = matchConnectionMatchId === matchId ? matchConnectionGeneration : null;
    Supabase.markMatchDisconnected(matchId, connectionId, generation, cb || function () {});
  }
  function reconnectMatch(matchId, cb) {
    if (!configured()) { if (cb) cb(null, { code: "AUTH_REQUIRED" }); return; }
    activeMatch = { matchId: matchId };
    matchConnectionMatchId = matchId;
    matchConnectionGeneration = null;
    Supabase.heartbeatMatch(matchId, connectionId, null, function (data, error) {
      if (!error) applyConnectionResult(data, matchId);
      if (cb) cb(data, error);
      startPresence();
    });
  }
  function rematch(matchId, cb) { Supabase.requestRematch(matchId, uuid(), cb); }
  function setOnline() {
    var previousGeneration = matchConnectionGeneration;
    activeMatch = null;
    matchConnectionGeneration = null;
    matchConnectionMatchId = null;
    presenceGeneration = null;
    if (configured()) Supabase.setPresence("online", null, connectionId, previousGeneration, function (data, error) { if (!error) applyConnectionResult(data, null); });
  }

  function subscribeChallenges(onEvent, onStatus) {
    if (challengeUnsubscribe) challengeUnsubscribe();
    challengeUnsubscribe = Supabase.subscribeChallenges(onEvent, onStatus);
    return function () { if (challengeUnsubscribe) challengeUnsubscribe(); challengeUnsubscribe = null; };
  }
  function onInvite(fn) {
    if (fn) inviteHandlers.push(fn);
    if (configured() && !challengeUnsubscribe) startPresence();
    return function () { inviteHandlers = inviteHandlers.filter(function (handler) { return handler !== fn; }); };
  }
  function challenge(targetId, mode, length, cb) { Supabase.sendMatchChallenge(targetId, mode, length, uuid(), cb); }
  function respondChallenge(id, accept, cb) { Supabase.respondMatchChallenge(id, accept, cb); }

  function onNetworkChange() {
    if (configured()) {
      emit("network", { online: global.navigator ? global.navigator.onLine !== false : true });
      startPresence();
      if (activeMatch) emit("match:reconnect", { matchId: activeMatch.matchId });
    }
  }
  if (global.addEventListener) {
    global.addEventListener("online", onNetworkChange);
    global.addEventListener("pageshow", onNetworkChange);
  }

  global.Net = {
    isLive: function () { return configured(); },
    on: on,
    startPresence: startPresence,
    stopPresence: stopPresence,
    onlineCount: onlineCount,
    refreshOnlineCount: refreshOnlineCount,
    findMatch: findMatch,
    cancelMatchmaking: cancelMatchmaking,
    recoverActiveMatch: recoverActiveMatch,
    subscribeMatch: subscribeMatch,
    getMatchState: getMatchState,
    submitGuess: submitGuess,
    forfeitMatch: forfeitMatch,
    disconnectMatch: disconnectMatch,
    reconnectMatch: reconnectMatch,
    rematch: rematch,
    setOnline: setOnline,
    subscribeChallenges: subscribeChallenges,
    onInvite: onInvite,
    challenge: challenge,
    respondChallenge: respondChallenge
  };
})(window);

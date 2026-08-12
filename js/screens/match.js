/* =====================================================================
   LOUTRIS — js/screens/match.js
   Shared gameplay screen for classic / multiplayer / teams / ranked /
   training / custom. Board + keyboard + HUD + opponent + team mechanics.
   Supports turn-based 1v1 shared-board duels with color-coded rows and turn indicators.
   ===================================================================== */
(function (global) {
  "use strict";

  function remoteSummary(data) {
    if (!data) return null;
    if (data.state) data = data.state;
    return data.match || data;
  }

  function remotePlayer(summary, playerNo) {
    for (var i = 0; i < (summary.players || []).length; i++) if (summary.players[i].player_no === playerNo) return summary.players[i];
    return null;
  }

  function remoteSide(summary) {
    var id = global.Supabase && Supabase.userId ? Supabase.userId() : null;
    var me = null, opponent = null;
    (summary.players || []).forEach(function (p) { if (p.user_id === id) me = p; else if (!opponent) opponent = p; });
    return { me: me, opponent: opponent };
  }

  function remotePid(playerNo) { return playerNo === 1 ? Game.P1 : Game.P2; }

  function projectRemote(summary, state) {
    var p1 = remotePlayer(summary, 1) || {};
    var p2 = remotePlayer(summary, 2) || {};
    var byUser = {};
    byUser[p1.user_id] = Game.P1;
    byUser[p2.user_id] = Game.P2;
    var status = summary.status === "active" ? "playing" : (summary.result === "draw" ? "draw" : (summary.winner_id === (Supabase.userId && Supabase.userId()) ? "won" : "lost"));
    var guesses = (summary.moves || []).map(function (move) {
      return { player: remotePid(move.player_no), row: move.row_no, word: move.word, eval: move.evaluation };
    });
    var keyStates = {};
    guesses.forEach(function (guess) { (guess.eval || []).forEach(function (clue) {
      var rank = { correct: 3, present: 2, absent: 1 }[clue.state] || 0;
      if (!keyStates[clue.letter] || rank > keyStates[clue.letter].rank) keyStates[clue.letter] = { state: clue.state, rank: rank };
    }); });
    return {
      kind: "duel",
      length: summary.length,
      maxRows: summary.max_attempts,
      answer: summary.answer || "",
      attemptLimits: { p1: p1.attempt_limit, p2: p2.attempt_limit },
      attempts: { p1: p1.attempts || 0, p2: p2.attempts || 0 },
      counts: { p1: p1.attempts || 0, p2: p2.attempts || 0 },
      guesses: guesses,
      keyStates: keyStates,
      starter: byUser[summary.starter_id],
      currentTurn: byUser[summary.current_player_id],
      winner: summary.winner_id ? (byUser[summary.winner_id] || null) : (summary.result === "draw" ? "draw" : null),
      status: status,
      clocks: { p1: p1.remaining_clock || 0, p2: p2.remaining_clock || 0 },
      turnDeadline: summary.turn_deadline
    };
  }

  function remoteErrorText(code) {
    var messages = {
      AUTH_REQUIRED: "Sign in to play online.",
      NOT_YOUR_TURN: "It is not your turn.",
      WORD_NOT_ALLOWED: "That word is not in the word list.",
      ALREADY_GUESSED: "Already guessed.",
      DUPLICATE_ACTION: "That move was already received. Syncing.",
      STALE_STATE: "The match changed. Syncing the latest turn.",
      TURN_EXPIRED: "The turn expired. Syncing the result.",
      MATCH_ENDED: "This match has ended.",
      MATCH_NOT_FOUND: "This match is no longer available.",
      MATCHMAKING_CONFLICT: "Matchmaking changed. Please try again.",
      PLAYER_BUSY: "A player is already in another match.",
      NETWORK_ERROR: "Connection lost. Reconnecting…",
      STALE_CONNECTION: "This tab is stale. Reconnecting this session."
    };
    return messages[code] || "The server rejected that move.";
  }

  function renderRemoteBoard(state) {
    var guesses = state.match.guesses || [];
    var rows = state.myBoard.rows;
    for (var r = 0; r < rows.length; r++) {
      var guess = null;
      for (var i = 0; i < guesses.length; i++) if (guesses[i].row === r) { guess = guesses[i]; break; }
      for (var c = 0; c < rows[r].length; c++) {
        var tile = rows[r][c];
        tile.className = "tile";
        tile.textContent = guess ? (guess.word[c] || "").toUpperCase() : "";
        if (guess) tile.classList.add(guess.eval[c] ? guess.eval[c].state : "filled");
      }
    }
    paintCurrentRow(state);
  }

  function updateRemoteState(state, summary) {
    var moveNumber = Number(summary.move_number || 0);
    var terminal = summary.status === "completed" || summary.status === "abandoned";
    if (state.lastServerMove != null && moveNumber < state.lastServerMove) return;
    if (state.lastServerMove === moveNumber && state.serverTerminal && !terminal) return;
    state.lastServerMove = moveNumber;
    state.serverTerminal = terminal;
    var sides = remoteSide(summary);
    if (sides.opponent) {
      state.opp = { name: sides.opponent.name || "PLAYER", avatar: sides.opponent.avatar || "LX", elo: sides.opponent.elo || 0 };
      state.oppId = sides.opponent.player_no === 1 ? Game.P1 : Game.P2;
    }
    state.server = summary;
    state.match = projectRemote(summary, state);
    renderRemoteBoard(state);
    updateKeyboard(state);
    updateTurnIndicator(state);
    updateDuelClocks(state);
    if (summary.status !== "active" && !state.resultShown) {
      state.resultShown = true;
      state.ended = true;
      if (state.clockInt) clearInterval(state.clockInt);
      showRemoteResult(state);
    }
  }

  function refreshRemoteState(state) {
    if (!state || state.disposed) return;
    state.refreshQueued = true;
    if (state.refreshInFlight) return;
    state.refreshInFlight = true;
    state.refreshQueued = false;
    var requestNo = ++state.refreshRequestNo;
    Net.getMatchState(state.matchId, function (data, error) {
      state.refreshInFlight = false;
      if (state.disposed || requestNo !== state.refreshRequestNo) return;
      if (error || !data) {
        if (state.connectionEl) state.connectionEl.textContent = "RECONNECTING…";
      } else {
        var summary = remoteSummary(data);
        if (summary) updateRemoteState(state, summary);
      }
      if (state.refreshQueued && !state.disposed) refreshRemoteState(state);
    });
  }

  function startRemoteClock(state) {
    function tick() {
      if (state.disposed || state.ended || !state.server) return;
      var deadline = Date.parse(state.server.turn_deadline || "") || 0;
      var left = Math.max(0, Math.ceil((deadline - Date.now()) / 1000));
      state.match.clocks[state.match.currentTurn] = left;
      updateDuelClocks(state);
      if (left <= 0 && !state.timeoutRefreshPending) {
        state.timeoutRefreshPending = true;
        refreshRemoteState(state);
        setTimeout(function () { state.timeoutRefreshPending = false; }, 1200);
      }
    }
    tick();
    state.clockInt = setInterval(tick, 1000);
  }

  function showRemoteResult(state) {
    var mine = null;
    (state.server.results || []).forEach(function (row) { if (row.user_id === (Supabase.userId && Supabase.userId())) mine = row; });
    mine = mine || { result: state.server.result === "draw" ? "draw" : "loss", guesses: state.match.attempts[state.myId] || 0, elo_delta: 0 };
    var won = mine.result === "win";
    var draw = mine.result === "draw";
    var abandoned = mine.result === "abandoned";
    var titleText = abandoned ? "MATCH ABANDONED" : (draw ? "DRAW" : (won ? "VICTORY" : "DEFEAT"));
    var titleCls = abandoned ? "draw" : (draw ? "draw" : (won ? "win" : "lose"));
    var answer = state.server.answer || "—";
    var card = UI.el("div", { class: "result-card " + (won ? "win" : "") }, [
      UI.el("div", { class: "result-medal", html: draw ? UI.ICON.star : (won ? UI.ICON.crown : UI.ICON.close) }),
      UI.el("div", { class: "result-title " + titleCls, text: titleText }),
      UI.el("div", { class: "result-sub", text: "Official server result" }),
      UI.el("div", { class: "result-word", text: answer.toUpperCase() }),
      UI.el("div", { class: "result-stats" }, [
        statBlock("GUESSES", String(mine.guesses || 0), won ? "g" : (draw ? "draw" : "")),
        statBlock("MODE", state.cfg.ranked ? "RANKED" : "CASUAL", "blue")
      ]),
      mine.elo_delta ? UI.el("div", { class: "elo-delta " + (mine.elo_delta >= 0 ? "up" : "down"), text: (mine.elo_delta >= 0 ? "▲ +" : "▼ ") + Math.abs(mine.elo_delta) + " ELO" }) : null,
      UI.el("div", { class: "result-actions" }, [
        UI.button("REMATCH", { primary: true, onclick: function () {
          Net.rematch(state.matchId, function (data, error) {
            if (error || !data || data.ok === false) { UI.toast("Could not send the rematch challenge.", "error"); return; }
            veil.remove(); exitMatch(state); UI.toast("Rematch challenge sent.", "success");
          });
        } }),
        UI.button("HOME", { onclick: function () { veil.remove(); exitMatch(state); } })
      ])
    ]);
    var veil = UI.veil(card, { cls: "result-veil" });
    state._resultVeil = veil;
    if (global.Supabase && Supabase.pull) {
      Supabase.pull(function (cloud) {
        if (cloud && Store.applyCloudSnapshot) Store.applyCloudSnapshot(cloud);
        if (global.App && App.refreshHome) App.refreshHome();
      });
    }
    Audio.play(won ? "win" : "lose");
    if (won) { UI.confetti(state.cfg.victAnim === "va_fireworks" ? 140 : 90); UI.flash("rgba(244,206,123,0.4)"); }
  }

  function openRemote(cfg) {
    cfg = cfg || {};
    var summary = remoteSummary(cfg.serverState);
    if (!cfg.matchId || !summary || summary.id !== cfg.matchId || !!cfg.ranked !== !!summary.ranked || (summary.mode !== "ranked" && summary.mode !== "casual")) {
      UI.toast("Could not verify the online match.", "error");
      return null;
    }
    var sides = remoteSide(summary);
    if (!sides.me || !sides.opponent) {
      UI.toast("You are not a participant in this match.", "error");
      return null;
    }
    var starter = summary.starter_id;
    var p1 = remotePlayer(summary, 1);
    var p2 = remotePlayer(summary, 2);
    var starterLimit = starter === (p1 && p1.user_id) ? (p1 && p1.attempt_limit) : (p2 && p2.attempt_limit);
    var otherLimit = starter === (p1 && p1.user_id) ? (p2 && p2.attempt_limit) : (p1 && p1.attempt_limit);
    if (summary.max_attempts !== 7 || starterLimit !== 4 || otherLimit !== 3) {
      UI.toast("The server returned an invalid duel configuration.", "error");
      return null;
    }
    var state = {
      cfg: cfg,
      matchId: cfg.matchId,
      server: summary,
      match: null,
      currentInput: "",
      busy: false,
      ended: false,
      resultShown: false,
      opp: { name: sides.opponent.name || "PLAYER", avatar: sides.opponent.avatar || "LX", elo: sides.opponent.elo || 0 },
      myId: sides.me.player_no === 1 ? Game.P1 : Game.P2,
      oppId: sides.opponent.player_no === 1 ? Game.P1 : Game.P2,
      clockInt: null,
      heartbeatInt: null,
      connectionEl: null,
      activeActionId: null,
      refreshInFlight: false,
      refreshQueued: false,
      refreshRequestNo: 0,
      timeoutRefreshPending: false,
      reconcileInt: null,
      disposed: false,
      _unload: null,
      _visibility: null
    };
    state.match = projectRemote(summary, state);
    cfg.sub = (cfg.length || summary.length) + "-letter · 7 chances · " + state.match.attemptLimits[state.myId] + " & " + state.match.attemptLimits[state.oppId] + " · " + (cfg.ranked ? "RANKED" : "CASUAL");

    var scr = UI.screen({ title: cfg.title || (cfg.ranked ? "RANKED DUEL" : "CASUAL DUEL"), sub: cfg.sub, onBack: function () { confirmExit(); } });
    scr.classList.add("match-screen");
    document.body.classList.add("match-active");
    var stage = UI.el("div", { class: "match" });
    scr._body.appendChild(stage);
    stage.appendChild(buildHUD(state));
    var connection = UI.el("div", { class: "remote-connection", text: "CONNECTED · SERVER AUTHORITATIVE" });
    state.connectionEl = connection;
    stage.appendChild(connection);
    var matchStage = UI.el("div", { class: "match-stage duel-stage" });
    var oppWrap = UI.el("div", { class: "opp-board-wrap" });
    matchStage.appendChild(oppWrap);
    var myWrap = UI.el("div", { class: "my-board-wrap" });
    var duelPanel = UI.el("div", { class: "duel-panel" });
    var c1 = UI.el("div", { class: "dp-clock p1" }, [UI.el("span", { class: "dp-clock-lbl", text: "P1" }), UI.el("span", { class: "dp-clock-val", text: fmtTime(state.match.clocks.p1) })]);
    var c2 = UI.el("div", { class: "dp-clock p2" }, [UI.el("span", { class: "dp-clock-lbl", text: "P2" }), UI.el("span", { class: "dp-clock-val", text: fmtTime(state.match.clocks.p2) })]);
    var turnIndicator = UI.el("div", { class: "turn-indicator" });
    state.clockP1El = c1; state.clockP2El = c2; state.turnIndicator = turnIndicator;
    duelPanel.appendChild(UI.el("div", { class: "dp-row" }, [c1, turnIndicator, c2]));
    myWrap.appendChild(duelPanel);
    var myBoard = buildBoard(summary.length, state.match.maxRows, false);
    myBoard.node.classList.add("duel");
    myBoard.node.querySelectorAll(".row").forEach(function (rowEl, row) { rowEl.setAttribute("data-owner", Game.rowOwner(state.match, row)); });
    myWrap.appendChild(myBoard.node);
    state.myBoard = myBoard;
    matchStage.appendChild(myWrap);
    var sideWrap = UI.el("div", { class: "match-side" });
    matchStage.appendChild(sideWrap);
    stage.appendChild(matchStage);
    var kbd = buildKeyboard(state);
    stage.appendChild(kbd.node); state.kbd = kbd;

    function keyHandler(e) {
      if (!UI.isTop(scr) || state.ended || state.busy || state.match.currentTurn !== state.myId) return;
      if (e.key === "Enter") { e.preventDefault(); submitRemote(state); }
      else if (e.key === "Backspace") { e.preventDefault(); backspace(state); }
      else if (/^[a-zA-Z]$/.test(e.key)) { e.preventDefault(); typeKey(state, e.key.toLowerCase()); }
    }
    window.addEventListener("keydown", keyHandler);
    state._keyHandler = keyHandler;
    UI.push(scr);
    Audio.play("enter");
    setupMobileLayout(state, scr, matchStage, myWrap, state.myBoard.node);
    updateRemoteState(state, summary);
    startRemoteClock(state);
    function subscribeAuthoritative() {
      if (state.disposed) return;
      if (state._unsubscribe) state._unsubscribe();
      state._unsubscribe = Net.subscribeMatch(state.matchId, function (event) {
        if (state.disposed) return;
        if (event && event.event_type === "opponent_disconnected" && event.actor_id !== (Supabase.userId && Supabase.userId())) {
          state.connectionEl.textContent = "OPPONENT DISCONNECTED · GRACE PERIOD";
          state.connectionEl.classList.add("warning");
        } else if (event && event.event_type === "opponent_reconnected" && event.actor_id !== (Supabase.userId && Supabase.userId())) {
          state.connectionEl.textContent = "OPPONENT RECONNECTED";
          state.connectionEl.classList.remove("warning");
        }
        refreshRemoteState(state);
      }, function (status) {
        if (state.disposed || !state.connectionEl) return;
        state.connectionEl.textContent = status === "SUBSCRIBED" ? "CONNECTED · SERVER AUTHORITATIVE" : "RECONNECTING…";
        state.connectionEl.classList.toggle("warning", status !== "SUBSCRIBED");
        if (status === "SUBSCRIBED") refreshRemoteState(state);
      });
    }
    subscribeAuthoritative();
    state._reconnect = function () {
      if (state.disposed || state.ended) return;
      state.connectionEl.textContent = "RECONNECTING…";
      Net.reconnectMatch(state.matchId, function (data, error) {
        if (state.disposed) return;
        if (error) { refreshRemoteState(state); return; }
        subscribeAuthoritative();
        refreshRemoteState(state);
      });
    };
    state._removeReconnect = Net.on("match:reconnect", function (info) {
      if (info && info.matchId === state.matchId) state._reconnect();
    });
    state._visibility = function () { if (document.hidden) Net.disconnectMatch(state.matchId); else state._reconnect(); };
    document.addEventListener("visibilitychange", state._visibility);
    state._unload = function () { if (!state.ended) Net.disconnectMatch(state.matchId); };
    window.addEventListener("beforeunload", state._unload);
    state.reconcileInt = setInterval(function () { if (!state.disposed && !state.ended) refreshRemoteState(state); }, 15000);
    state.cleanup = function () {
      state.disposed = true;
      document.body.classList.remove("match-active");
      window.removeEventListener("keydown", keyHandler);
      if (state._visibility) document.removeEventListener("visibilitychange", state._visibility);
      if (state._unload) window.removeEventListener("beforeunload", state._unload);
      if (state._removeReconnect) state._removeReconnect();
      if (state._unsubscribe) state._unsubscribe();
      if (state.clockInt) clearInterval(state.clockInt);
      if (state.reconcileInt) clearInterval(state.reconcileInt);
      if (state._mobileLayoutCleanup) state._mobileLayoutCleanup();
      Net.setOnline();
    };
    return state;
  }

  function submitRemote(state) {
    if (state.busy || state.ended || state.match.currentTurn !== state.myId) return;
    var word = state.currentInput.toLowerCase();
    if (word.length !== state.match.length) { shakeRow(state); Audio.play("error"); UI.toast("Not enough letters", "error"); return; }
    state.busy = true;
    var actionId = uuidForRemote();
    state.activeActionId = actionId;
    Net.submitGuess(state.matchId, actionId, state.server.current_round, state.server.current_row, word, function (data, error) {
      if (state.disposed || state.activeActionId !== actionId) return;
      state.busy = false;
      state.activeActionId = null;
      if (error) { UI.toast(remoteErrorText(error.code), "error"); refreshRemoteState(state); return; }
      if (data && data.ok === false) { UI.toast(remoteErrorText(data.error), "error"); refreshRemoteState(state); return; }
      state.currentInput = "";
      var next = remoteSummary(data && data.state ? data.state : data);
      if (next) updateRemoteState(state, next); else refreshRemoteState(state);
    });
  }

  function uuidForRemote() {
    if (global.crypto && crypto.randomUUID) return crypto.randomUUID();
    return "xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx".replace(/[xy]/g, function (c) { var r = Math.random() * 16 | 0, v = c === "x" ? r : (r & 3 | 8); return v.toString(16); });
  }

  function open(cfg) {
    cfg = cfg || {};
    if (cfg.remoteMatch) return openRemote(cfg);
    cfg.length = cfg.length || 5;
    cfg.maxGuesses = cfg.maxGuesses || 6;
    var s = Store.get();

    var isDuel = cfg.opponent && !cfg.teams;
    var match;

    if (isDuel) {
      match = Game.createDuel({
        length: cfg.length,
        daily: cfg.subMode === "daily",
        answer: cfg.answer,
        clockPerPlayer: cfg.duelClock || 90,
        starter: undefined
      });
    } else {
      match = Game.createMatch({
        length: cfg.length,
        maxGuesses: cfg.maxGuesses,
        daily: cfg.subMode === "daily",
        answer: cfg.answer,
        maxHints: cfg.hints != null ? cfg.hints : 1,
        hardMode: cfg.hardMode,
        timeLimit: cfg.timeLimit || 0
      });
    }

    var state = {
      cfg: cfg, match: match,
      startedAt: Date.now(),
      currentInput: "",
      busy: false,
      ended: false,
      timeLeft: cfg.timeLimit || 0,
      timerInt: null,
      opp: cfg.opponent || null,
      oppMatch: null, oppGuessCount: 0, oppDone: false, oppWon: false,
      spectators: cfg.spectators || Math.floor(Math.random() * 6),
      chatLog: cfg.teams ? [{ who: "SYSTEM", text: "Team channel ready. Coordinate your guesses!", sys: true }] : [],
      votes: {}, // for team mode
      teammates: cfg.teammates || [],
    };

    if (isDuel) {
      state.myId = Game.P1;
      state.oppId = Game.P2;
    }

    // ---- Build screen ----
    if (isDuel && !cfg.sub) {
      // Show the live attempt split: starter gets the extra chance.
      cfg.sub = (cfg.length + "-letter") + " · " + match.maxRows + " chances · " +
        match.attemptLimits[state.myId] + " & " + match.attemptLimits[state.oppId] +
        " · " + (cfg.ranked ? "RANKED" : "CASUAL");
    }
    var scr = UI.screen({
      title: cfg.title || modeTitle(cfg),
      sub: cfg.sub || modeSub(cfg),
      onBack: function () { confirmExit(); }
    });
    scr.classList.add("match-screen");
    document.body.classList.add("match-active");
    var stage = UI.el("div", { class: "match" });
    scr._body.appendChild(stage);

    // HUD
    var hud = buildHUD(state);
    stage.appendChild(hud);

    var isSolo = !isDuel && !cfg.teams && !state.opp;
    var matchStage = UI.el("div", { class: "match-stage" + (isSolo ? " solo" : "") + (isDuel ? " duel-stage" : "") });

      // Opponent mini board (left) — only for competitive modes (not 1v1 duels)
      var oppWrap = UI.el("div", { class: "opp-board-wrap" });
      if (isDuel) {
        // MATCH DETAILS panel removed
      } else if (cfg.teams) {
        oppWrap.appendChild(UI.el("div", { class: "opp-head", text: "YOUR TEAM" }));
        cfg.teammates.forEach(function (tm) {
          oppWrap.appendChild(UI.el("div", { class: "friend-row" }, [
            UI.el("div", { class: "fr-av online", text: tm.avatar }),
            UI.el("div", { class: "fr-main" }, [UI.el("div", { class: "fr-name", text: tm.name }), UI.el("div", { class: "fr-status", text: "ready · " + tm.elo + " ELO" })])
          ]));
        });
      } else if (state.opp) {
        oppWrap.appendChild(UI.el("div", { class: "opp-head", html: '<span class="live"></span> ' + escapeHtml(state.opp.name) + " · LIVE" }));
        var oppBoard = buildBoard(cfg.length, cfg.maxGuesses, true);
        oppWrap.appendChild(oppBoard.node);
        state.oppBoard = oppBoard;
      }
      matchStage.appendChild(oppWrap);

      // My board (center)
      var myWrap = UI.el("div", { class: "my-board-wrap" });
      
      // Duel panel: [Clock P1] [TURN INDICATOR] [Clock P2] above the board
      if (isDuel) {
        var duelPanel = UI.el("div", { class: "duel-panel" });
        var dpRow = UI.el("div", { class: "dp-row" });
        var c1 = UI.el("div", { class: "dp-clock p1" }, [UI.el("span", { class: "dp-clock-lbl", text: "P1" }), UI.el("span", { class: "dp-clock-val", text: fmtTime(state.match.clocks[Game.P1]) })]);
        var c2 = UI.el("div", { class: "dp-clock p2" }, [UI.el("span", { class: "dp-clock-lbl", text: "P2" }), UI.el("span", { class: "dp-clock-val", text: fmtTime(state.match.clocks[Game.P2]) })]);
        var turnIndicator = UI.el("div", { class: "turn-indicator" });
        state.clockP1El = c1;
        state.clockP2El = c2;
        state.turnIndicator = turnIndicator;
        dpRow.appendChild(c1);
        dpRow.appendChild(turnIndicator);
        dpRow.appendChild(c2);
        duelPanel.appendChild(dpRow);
        myWrap.appendChild(duelPanel);
      }

      var myBoard = buildBoard(cfg.length, isDuel ? state.match.maxRows : cfg.maxGuesses, false);
      if (isDuel) {
        myBoard.node.classList.add("duel");
        // P1: 4 chances, P2: 3 — the final (7th) row always belongs to the
        // starter (the first mover), so starter == finisher.
        myBoard.node.querySelectorAll(".row").forEach(function (rowEl, r) {
          rowEl.setAttribute("data-owner", Game.rowOwner(state.match, r));
        });
      }
      myWrap.appendChild(myBoard.node);
      state.myBoard = myBoard;

      if (isDuel) {
        updateTurnIndicator(state);
      }

      // Controls under board
      var ctrls = UI.el("div", { class: "flex aic jcc gap12" });
      if (!isDuel) {
        if (cfg.subMode === "unlimited" || cfg.mode === "training") {
          ctrls.appendChild(UI.button("NEW WORD", { icon: "↻", onclick: function () { restart(state); }, ghost: true, sm: true }));
        }
      }
      myWrap.appendChild(ctrls);
      matchStage.appendChild(myWrap);

      // Side panel (right): chat/vote/spectators
      var sideWrap = UI.el("div", { class: "match-side" });
      buildSidePanel(sideWrap, state);
      matchStage.appendChild(sideWrap);

      stage.appendChild(matchStage);

    // Keyboard
    var kbd = buildKeyboard(state);
    stage.appendChild(kbd.node);
    state.kbd = kbd;

    // wire physical keyboard
    function keyHandler(e) {
      if (!UI.isTop(scr)) return;
      if (state.ended || state.busy) return;
      if (isDuel && state.match.currentTurn !== state.myId) return;
      var k = e.key;
      if (k === "Enter") { e.preventDefault(); submit(state); }
      else if (k === "Backspace") { e.preventDefault(); backspace(state); }
      else if (/^[a-zA-Z]$/.test(k)) { e.preventDefault(); typeKey(state, k.toLowerCase()); }
    }
    window.addEventListener("keydown", keyHandler);
    state._keyHandler = keyHandler;

    // ---- native phone keyboard input ----
    if (window.matchMedia && window.matchMedia("(max-width: 767px)").matches) {
      var nat = document.createElement("input");
      nat.type = "text";
      nat.className = "native-kb-input";
      nat.setAttribute("autocapitalize", "off");
      nat.setAttribute("autocomplete", "off");
      nat.setAttribute("autocorrect", "off");
      nat.setAttribute("spellcheck", "false");
      nat.setAttribute("enterkeyhint", "done");
      nat.addEventListener("input", function () { nat.value = ""; });
      scr.appendChild(nat);
      function focusNative() {
        if (state.ended || state.busy) return;
        if (isDuel && state.match.currentTurn !== state.myId) return;
        scr.classList.add("native-kb");
        try { nat.focus({ preventScroll: true }); } catch (e) { nat.focus(); }
      }
      nat.addEventListener("focus", function () {
        scr.classList.add("native-kb");
        if (state._scheduleMobileLayout) state._scheduleMobileLayout();
      });
      nat.addEventListener("blur", function () {
        scr.classList.remove("native-kb");
        if (state._scheduleMobileLayout) state._scheduleMobileLayout();
      });
      var boardEl = stage.querySelector(".board");
      if (boardEl) boardEl.addEventListener("pointerup", focusNative);
      state._nativeInput = nat;
    }

    UI.push(scr);
    Audio.play("enter");
    setupMobileLayout(state, scr, matchStage, myWrap, state.myBoard.node);

    // start timer
    if (isDuel) startDuelClock(state);
    else if (state.timeLeft > 0) startTimer(state);

    // Explicitly local bot opponents remain available only to Practice callers.
    if (state.cfg.mode === "training" && state.opp && state.opp.bot === true) {
      if (isDuel && state.match.currentTurn === state.oppId) triggerBotTurn(state);
      else if (!isDuel) startBotOpponent(state);
    }

    // cleanup on pop
    state.cleanup = function () {
      document.body.classList.remove("match-active");
      window.removeEventListener("keydown", keyHandler);
      if (state._nativeInput) { state._nativeInput.blur(); state._nativeInput = null; }
      if (state._mobileLayoutCleanup) state._mobileLayoutCleanup();
      if (state.timerInt) clearInterval(state.timerInt);
      if (state.clockInt) clearInterval(state.clockInt);
      if (state._oppTimer) clearTimeout(state._oppTimer);
    };

    return state;
  }

  function setupMobileLayout(state, scr, matchStage, myWrap, boardEl) {
    if (!window.matchMedia || !window.matchMedia("(max-width: 767px)").matches) return;

    var viewport = window.visualViewport;
    var raf = 0;
    var disposed = false;
    var cleanups = [];

    function viewportHeight() {
      return viewport && viewport.height ? viewport.height : window.innerHeight;
    }

    function schedule() {
      if (disposed || raf) return;
      var run = function () {
        raf = 0;
        fit();
      };
      raf = window.requestAnimationFrame ? window.requestAnimationFrame(run) : window.setTimeout(run, 0);
    }

    function fit() {
      if (disposed) return;
      var height = viewportHeight();
      if (!height) return;
      scr.style.setProperty("--mobile-vh", height + "px");

      var rows = boardEl.querySelectorAll(".row");
      var firstTile = boardEl.querySelector(".tile");
      if (!rows.length || !firstTile || !myWrap.clientHeight) return;

      var boardStyle = window.getComputedStyle(boardEl);
      var rowStyle = window.getComputedStyle(rows[0]);
      var wrapStyle = window.getComputedStyle(myWrap);
      var duelPanel = myWrap.querySelector(".duel-panel");
      var controls = myWrap.querySelector(".flex");
      var rowGap = parseFloat(boardStyle.rowGap) || parseFloat(boardStyle.gap) || 0;
      var columnGap = parseFloat(rowStyle.columnGap) || parseFloat(rowStyle.gap) || 0;
      var wrapGap = parseFloat(wrapStyle.rowGap) || parseFloat(wrapStyle.gap) || 0;
      var rowVerticalExtra = (parseFloat(rowStyle.paddingTop) || 0) + (parseFloat(rowStyle.paddingBottom) || 0) +
        (parseFloat(rowStyle.borderTopWidth) || 0) + (parseFloat(rowStyle.borderBottomWidth) || 0);
      var rowHorizontalExtra = (parseFloat(rowStyle.paddingLeft) || 0) + (parseFloat(rowStyle.paddingRight) || 0) +
        (parseFloat(rowStyle.borderLeftWidth) || 0) + (parseFloat(rowStyle.borderRightWidth) || 0);
      var fixedHeight = (duelPanel ? duelPanel.offsetHeight + (parseFloat(window.getComputedStyle(duelPanel).marginBottom) || 0) : 0) +
        (controls ? controls.offsetHeight : 0) + wrapGap * Math.max(0, myWrap.children.length - 1);
      var heightBudget = myWrap.clientHeight - fixedHeight;
      var heightTile = (heightBudget - rowGap * (rows.length - 1) - rowVerticalExtra * rows.length) / rows.length;
      var widthTile = (myWrap.clientWidth - rowHorizontalExtra - columnGap * (state.match.length - 1)) / state.match.length;
      var tile = Math.floor(Math.min(heightTile, widthTile));
      tile = Math.min(48, Math.max(16, tile));
      boardEl.style.setProperty("--tile", tile + "px");
    }

    function addListener(target, event, handler) {
      target.addEventListener(event, handler, { passive: true });
      cleanups.push(function () { target.removeEventListener(event, handler); });
    }

    addListener(window, "resize", schedule);
    addListener(window, "orientationchange", schedule);
    if (viewport) {
      addListener(viewport, "resize", schedule);
      addListener(viewport, "scroll", schedule);
    }

    if (window.ResizeObserver) {
      var observer = new ResizeObserver(schedule);
      observer.observe(scr);
      observer.observe(matchStage);
      observer.observe(myWrap);
      cleanups.push(function () { observer.disconnect(); });
    }

    state._scheduleMobileLayout = schedule;
    state._mobileLayoutCleanup = function () {
      disposed = true;
      if (raf) {
        if (window.cancelAnimationFrame) window.cancelAnimationFrame(raf);
        else window.clearTimeout(raf);
      }
      cleanups.forEach(function (cleanup) { cleanup(); });
      scr.style.removeProperty("--mobile-vh");
      state._scheduleMobileLayout = null;
      state._mobileLayoutCleanup = null;
    };

    schedule();
  }

  function buildHUD(state) {
    var cfg = state.cfg, s = Store.get();
    var me = { name: s.profile.name, avatar: s.profile.avatar, elo: s.ranked.elo, rank: Data.rankFromElo(s.ranked.elo) };
    var opp = state.opp;
    var isDuel = Game.isDuel(state.match);
    var isSolo = !isDuel && !opp;
    var centerChildren = [];

    if (isDuel) {
      centerChildren.push(UI.el("div", { class: "hud-mode", text: "1V1 DUEL" }));
    } else if (state.opp) {
      centerChildren.push(UI.el("div", { class: "hud-mode", text: (cfg.ranked ? "RANKED DUEL" : "CASUAL DUEL") }));
    } else {
      centerChildren.push(UI.el("div", { class: "hud-mode", text: (cfg.mode || "CLASSIC").toUpperCase() }));
    }

    if (!isDuel && !state.opp) {
      centerChildren.push(state.timeLeft > 0 ? UI.el("div", { class: "hud-timer", text: fmtTime(state.timeLeft) }) : UI.el("div", { class: "hud-round", text: cfg.subMode ? cfg.subMode.toUpperCase() : "MATCH" }));
    }

    var hud = UI.el("div", { class: "match-hud" + (isSolo ? " solo" : "") }, [
      UI.el("div", { class: "hud-vs" }, [
        isDuel ? nameTag(me, true, state) : playerBlock(me, true, state),
        UI.el("div", { class: "hud-center" }, centerChildren),
        isDuel ? nameTag(opp, false, state) : (opp ? playerBlock(opp, false, state) : null)
      ])
    ]);
    state.hudTimer = $(".hud-timer", hud);
    return hud;
  }

  function nameTag(p, isMe, state) {
    var pId = isMe ? state.myId : state.oppId;
    var node = UI.el("div", { class: "hud-name-tag " + pId }, [
      UI.el("span", { class: "hud-tag-name", text: p.name }),
      UI.el("span", { class: "hud-tag-elo", text: p.elo + " ELO" })
    ]);
    if (isMe) state.meHud = node; else state.oppHud = node;
    return node;
  }

  function playerBlock(p, isMe, state) {
    var isDuel = Game.isDuel(state.match);
    var pId = isMe ? state.myId : state.oppId;
    var cls = "hud-player" + (isMe ? " me" : "");
    var avCls = "hud-av";

    if (isDuel) {
      cls += " " + pId;
      avCls += " " + pId;
    }

    var prog = 0;
    if (isDuel) {
      prog = Math.min(100, ((state.match.attempts[pId] || 0) / state.match.attemptLimits[pId]) * 100);
    } else {
      var m = isMe ? state.match : state.oppMatch;
      prog = m ? Math.min(100, (m.guesses.length / state.match.maxGuesses) * 100) : 0;
    }

    var node = UI.el("div", { class: cls }, [
      UI.el("div", { class: avCls, text: p.avatar || (p.name || "?").slice(0, 2) }),
      UI.el("div", { class: "hud-info" }, [
        UI.el("div", { class: "hud-name-row" }, [
          UI.el("div", { class: "hud-pn", text: isMe ? p.name : p.name }),
          UI.el("div", { class: "hud-pr", text: p.elo ? (p.elo + " ELO") : "" })
        ]),
        UI.el("div", { class: "hud-pbar" }, [UI.el("i", { style: { width: prog + "%" } })])
      ])
    ]);
    if (isMe) state.meHud = node; else state.oppHud = node;
    return node;
  }

  function updateHudProgress(state) {
    var isDuel = Game.isDuel(state.match);
    if (isDuel) return; // progress shown in duel panel clocks
    if (state.meHud) { var i = $(".hud-pbar > i", state.meHud); if (i) i.style.width = Math.min(100, (state.match.guesses.length / state.match.maxGuesses) * 100) + "%"; }
    if (state.oppHud && state.oppMatch) { var j = $(".hud-pbar > i", state.oppHud); if (j) j.style.width = Math.min(100, (state.oppMatch.guesses.length / state.oppMatch.maxGuesses) * 100) + "%"; }
  }

  function buildBoard(len, rows, mini) {
    var node = UI.el("div", { class: "board length" + len + (mini ? " mini" : "") });
    var rowNodes = [];
    for (var r = 0; r < rows; r++) {
      var row = UI.el("div", { class: "row" });
      var tiles = [];
      for (var c = 0; c < len; c++) { var t = UI.el("div", { class: "tile" }); row.appendChild(t); tiles.push(t); }
      node.appendChild(row); rowNodes.push(tiles);
    }
    return { node: node, rows: rowNodes };
  }

  function buildKeyboard(state) {
    var layout = ["qwertyuiop", "asdfghjkl", "zxcvbnm"];
    var node = UI.el("div", { class: "keyboard" });
    var keyNodes = {};
    layout.forEach(function (line, li) {
      var row = UI.el("div", { class: "kbd-row" });
      if (li === 2) row.appendChild(makeKey("ENTER", "wide", state, "enter"));
      for (var i = 0; i < line.length; i++) {
        var ch = line[i];
        var k = makeKey(ch.toUpperCase(), "", state, ch);
        keyNodes[ch] = k; row.appendChild(k);
      }
      if (li === 2) row.appendChild(makeKey("⌫", "wide", state, "back"));
      node.appendChild(row);
    });
    return { node: node, keys: keyNodes };
  }

  function makeKey(label, extra, state, key) {
    var k = UI.el("button", { class: "key" + (extra ? " " + extra : ""), text: label });
    k.addEventListener("click", function () {
      Audio.unlock(); Audio.play("click");
      if (state.ended || state.busy) return;
      if (key === "enter") submit(state);
      else if (key === "back") backspace(state);
      else typeKey(state, key);
    });
    k.addEventListener("mouseenter", function () { Audio.play("hover"); });
    return k;
  }

  function buildSidePanel(sideWrap, state) {
    if (state.cfg.teams || (state.opp && state.cfg.mode === "custom")) {
      var msgs = UI.el("div", { class: "chat-msgs" });
      state.chatMsgsEl = msgs;
      renderChat(state);
      var input = UI.el("input", { class: "input", placeholder: "Send a message..." });
      input.addEventListener("keydown", function (e) { if (e.key === "Enter" && input.value.trim()) { sendChat(state, input.value.trim()); input.value = ""; } });
      sideWrap.appendChild(UI.el("div", { class: "chat-box gcard" }, [
        UI.el("div", { class: "ghead" }, [UI.el("div", { class: "gtitle", html: "TEAM <span class='accent'>CHAT</span>" })]),
        msgs, UI.el("div", { class: "chat-input" }, [input])
      ]));
      if (state.cfg.teams) {
        var voteBox = UI.el("div", { class: "gcard" }, [
          UI.el("div", { class: "ghead" }, [UI.el("div", { class: "gtitle", html: "WORD <span class='accent'>VOTE</span>" })]),
          UI.el("div", { class: "vote-list", text: "Propose a word with ENTER; teammates vote." })
        ]);
        state.voteListEl = $(".vote-list", voteBox);
        sideWrap.appendChild(voteBox);
      }
    } else if (state.opp) {
      // MATCH INFO panel removed
    }
  }

  // ---- Input handling ----
  function typeKey(state, ch) {
    var isDuel = Game.isDuel(state.match);
    if (isDuel && state.match.currentTurn !== state.myId) return;
    if (state.currentInput.length >= state.match.length) return;
    state.currentInput += ch;
    Audio.play("type");
    paintCurrentRow(state);
  }

  function backspace(state) {
    var isDuel = Game.isDuel(state.match);
    if (isDuel && state.match.currentTurn !== state.myId) return;
    state.currentInput = state.currentInput.slice(0, -1);
    Audio.play("back");
    paintCurrentRow(state);
  }

  function paintCurrentRow(state) {
    var r = state.match.guesses.length;
    var tiles = state.myBoard.rows[r];
    if (!tiles) return;
    for (var i = 0; i < tiles.length; i++) {
      var ch = state.currentInput[i] || "";
      tiles[i].textContent = ch.toUpperCase();
      tiles[i].className = "tile";
      if (ch) { tiles[i].classList.add("filled"); tiles[i].textContent = ch.toUpperCase(); }
      else if (isHinted(state, i)) { var h = hintAt(state, i); tiles[i].classList.add("hint"); tiles[i].textContent = h.letter.toUpperCase(); }
      else { tiles[i].textContent = ""; }
    }
  }

  function isHinted(state, pos) { return !Game.isDuel(state.match) && state.match.hints.some(function (h) { return h.pos === pos; }); }
  function hintAt(state, pos) { if (Game.isDuel(state.match)) return null; for (var i = 0; i < state.match.hints.length; i++) if (state.match.hints[i].pos === pos) return state.match.hints[i]; return null; }

  function submit(state) {
    if (state.busy || state.ended) return;
    var isDuel = Game.isDuel(state.match);
    if (isDuel && state.match.currentTurn !== state.myId) return;

    var word = state.currentInput.toLowerCase();
    if (word.length !== state.match.length) { shakeRow(state); Audio.play("error"); UI.toast("Not enough letters", "error"); return; }

    var res;
    if (isDuel) {
      res = Game.submitDuelGuess(state.match, state.myId, word);
    } else {
      res = Game.submitGuess(state.match, word);
    }

    if (!res.ok) { shakeRow(state); Audio.play("error"); UI.toast(res.error, "error"); return; }
    state.currentInput = "";
    state.busy = true;
    var rIdx = state.match.guesses.length - 1;
    animateRow(state, rIdx, res.eval, function () {
      state.busy = false;
      updateKeyboard(state);
      updateHudProgress(state);

      if (isDuel) {
        updateTurnIndicator(state);
        if (state.match.status !== "playing") {
          endMatch(state);
        } else {
          if (state.cfg.mode === "training" && state.opp && state.opp.bot === true) triggerBotTurn(state);
        }
      } else {
        if (state.cfg.teams) teamComment(state, word);
        if (state.match.status !== "playing") endMatch(state);
      }
    });
  }

  function shakeRow(state) {
    var r = state.match.guesses.length;
    var tiles = state.myBoard.rows[r]; if (!tiles) return; var parent = tiles[0].parentNode; UI.shake(parent);
  }

  function animateRow(state, r, ev, done) {
    var tiles = state.myBoard.rows[r]; if (!tiles) { done && done(); return; }
    var delay = 0;
    tiles.forEach(function (t, i) {
      setTimeout(function () {
        t.classList.add("flip");
        Audio.play("flip");
        setTimeout(function () {
          t.classList.add(ev[i].state);
          t.classList.remove("filled");
          Audio.play(ev[i].state);
        }, 250);
      }, delay); delay += 280;
    });
    setTimeout(function () { tiles.forEach(function (t) { t.classList.remove("flip"); }); done && done(); }, delay + 200);
  }

  function updateKeyboard(state) {
    var ks = state.match.keyStates;
    Object.keys(ks).forEach(function (ch) {
      var node = state.kbd.keys[ch]; if (!node) return;
      node.classList.remove("correct", "present", "absent");
      node.classList.add(ks[ch].state);
    });
  }

  function useHint(state, board) {
    if (Game.isDuel(state.match)) return;
    var h = Game.useHint(state.match);
    if (!h) { UI.toast("No hints left", "error"); Audio.play("error"); return; }
    Audio.play("hint");
    paintCurrentRow(state);
    UI.toast("Hint revealed: " + h.letter.toUpperCase() + " at position " + (h.pos + 1), "gold");
  }

  function updateTurnIndicator(state) {
    if (!state.turnIndicator) return;
    var duel = state.match;
    UI.clear(state.turnIndicator);

    var r = duel.guesses.length;
    var rows = state.myBoard.node.querySelectorAll(".row");
    rows.forEach(function (rowEl, idx) {
      if (idx === r && duel.status === "playing") {
        rowEl.classList.add("active-turn");
      } else {
        rowEl.classList.remove("active-turn");
      }
    });

    if (duel.status !== "playing") {
      state.turnIndicator.className = "turn-indicator locked";
      state.turnIndicator.appendChild(UI.el("div", { text: "MATCH OVER" }));
      updateDuelClocks(state);
      return;
    }

    var activeOwner = "p1";
    if (r > 0) {
      var lastRow = rows[r];
      if (lastRow) activeOwner = lastRow.getAttribute("data-owner") === "P2" ? "p2" : "p1";
    } else {
      var firstRow = rows[0];
      if (firstRow) activeOwner = firstRow.getAttribute("data-owner") === "P2" ? "p2" : "p1";
    }

    if (duel.currentTurn === state.myId) {
      state.turnIndicator.className = "turn-indicator " + activeOwner + " is-mine";
      state.turnIndicator.appendChild(UI.el("span", { class: "ti-dot" }));
      state.turnIndicator.appendChild(UI.el("div", { class: "ti-lbl mine", text: "YOUR TURN" }));
    } else {
      state.turnIndicator.className = "turn-indicator " + activeOwner + " is-theirs";
      state.turnIndicator.appendChild(UI.el("span", { class: "ti-dot" }));
      state.turnIndicator.appendChild(UI.el("div", { class: "ti-lbl", text: escapeHtml(state.opp.name).toUpperCase() + "'S TURN" }));
    }
    updateDuelClocks(state);
  }

  // ---- Timer ----
  function startTimer(state) {
    state.timerInt = setInterval(function () {
      state.timeLeft--;
      if (state.hudTimer) { state.hudTimer.textContent = fmtTime(state.timeLeft); if (state.timeLeft <= 10) state.hudTimer.classList.add("low"); }
      if (state.timeLeft <= 5 && state.timeLeft > 0) Audio.play("countdown");
      if (state.timeLeft <= 0) { clearInterval(state.timerInt); state.timeLeft = 0; if (!state.ended) { Audio.play("go"); timeoutLoss(state); } }
    }, 1000);
  }

  // Chess-clock for 1v1 duels: only the player whose turn it is loses
  // time. Animation periods (busy) are free for both sides.
  function startDuelClock(state) {
    state.clockInt = setInterval(function () {
      if (state.ended || state.match.status !== "playing") return;
      if (state.busy) return; // free phase during flip animations
      var timedOut = Game.tickDuelClock(state.match);
      updateDuelClocks(state);
      if (timedOut) {
        clearInterval(state.clockInt);
        if (!state.ended) { Audio.play("go"); timeoutLoss(state); }
      }
    }, 1000);
    updateDuelClocks(state);
  }

  function updateDuelClocks(state) {
    if (!state.clockP1El || !state.clockP2El) return;
    state.clockP1El.textContent = fmtTime(state.match.clocks[Game.P1]);
    state.clockP2El.textContent = fmtTime(state.match.clocks[Game.P2]);
    var active = state.match.status === "playing" ? state.match.currentTurn : null;
    state.clockP1El.classList.toggle("active", active === Game.P1);
    state.clockP2El.classList.toggle("active", active === Game.P2);
    if (state.match.clocks[Game.P1] <= 10) state.clockP1El.classList.add("low");
    if (state.match.clocks[Game.P2] <= 10) state.clockP2El.classList.add("low");
  }

  function fmtTime(sec) { if (sec <= 0) return "0:00"; var m = Math.floor(sec / 60), s = sec % 60; return m + ":" + (s < 10 ? "0" : "") + s; }
  function timeoutLoss(state) {
    if (Game.isDuel(state.match)) {
      state.match.winner = state.oppId;
    }
    state.match.status = "lost";
    endMatch(state);
  }

  // ---- Bot Opponent 1v1 turn trigger ----
  function triggerBotTurn(state) {
    if (state.ended) return;
    var duel = state.match;
    if (duel.currentTurn !== state.oppId) return;

    // Do NOT set busy during the bot's thinking delay, so the bot's own
    // chess-clock keeps ticking. Human input is already blocked because
    // it isn't their turn. busy is only raised for the flip animation.
    updateTurnIndicator(state);

    setTimeout(function () {
      var botWord = Game.botGuess(duel, state.opp.skill || 0.5);
      if (!botWord) botWord = Data.randomAnswer(duel.length);

      var rowIdx = duel.guesses.length;
      var tiles = state.myBoard.rows[rowIdx];
      if (tiles) {
        tiles.forEach(function (t, i) {
          setTimeout(function () {
            t.textContent = botWord[i].toUpperCase();
            t.classList.add("filled");
            Audio.play("type");
          }, i * 150);
        });
      }

      setTimeout(function () {
        var res = Game.submitDuelGuess(duel, state.oppId, botWord);
        if (res.ok) {
          state.busy = true;
          animateRow(state, rowIdx, res.eval, function () {
            state.busy = false;
            updateKeyboard(state);
            updateHudProgress(state);
            updateTurnIndicator(state);
            if (duel.status !== "playing") {
              endMatch(state);
            }
          });
        } else {
          state.busy = false;
          duel.currentTurn = state.myId; // rescue
          updateTurnIndicator(state);
        }
      }, botWord.length * 150 + 400);

    }, 1200 + Math.random() * 800);
  }

  // ---- Standard bot opponent (non-1v1 race mode) ----
  function startBotOpponent(state) {
    state.oppSim = Game.simulateOpponent({
      answer: state.match.answer,
      length: state.match.length,
      maxGuesses: state.match.maxGuesses,
      skill: state.opp.skill,
      speed: state.opp.speed
    }, function (guess, idx, om) {
      state.oppMatch = om; state.oppGuessCount = idx + 1;
      paintOpponentRow(state, idx, guess, om.evaluations[idx]);
      updateHudProgress(state);
    }, function (om) {
      state.oppDone = true; state.oppWon = (om.status === "won");
      updateHudProgress(state);
      if (state.cfg.ranked && state.match.status === "playing" && state.oppWon) {
        if (state.cfg.raceMode) { state.match.status = "lost"; endMatch(state); }
      }
    });
  }

  function paintOpponentRow(state, r, guess, ev) {
    if (!state.oppBoard) return;
    var tiles = state.oppBoard.rows[r]; if (!tiles) return;
    tiles.forEach(function (t, i) {
      setTimeout(function () { t.textContent = (guess[i] || "").toUpperCase(); t.classList.add("filled"); Audio.play("type"); }, i * 70);
    });
    setTimeout(function () {
      tiles.forEach(function (t, i) {
        setTimeout(function () { t.classList.add("flip", ev[i].state); t.classList.remove("filled"); }, i * 120);
      });
    }, guess.length * 70 + 250);
  }

  // ---- Team mechanics ----
  function teamComment(state, word) {
    var reactions = ["Good guess!", "Hmm, " + word.toUpperCase() + "?", "I trust the call.", "Risky one!", "Nice logic."];
    if (state.teammates && state.teammates.length) {
      var tm = state.teammates[Math.floor(Math.random() * state.teammates.length)];
      sendChat(state, reactions[Math.floor(Math.random() * reactions.length)], tm.name);
    }
    if (state.voteListEl) {
      UI.clear(state.voteListEl);
      var votes = Math.floor(Math.random() * state.teammates.length) + 1;
      state.voteListEl.appendChild(UI.el("div", { class: "vote-row" }, [UI.el("div", { class: "vword", text: word.toUpperCase() }), UI.el("div", { class: "vcount", text: votes + "/" + (state.teammates.length + 1) + " votes" })]));
    }
  }

  function sendChat(state, text, who) {
    who = who || Store.get().profile.name;
    state.chatLog.push({ who: who, text: text });
    if (state.chatLog.length > 50) state.chatLog.shift();
    renderChat(state);
    if (!who || who === Store.get().profile.name) Audio.play("click");
  }

  function renderChat(state) {
    if (!state.chatMsgsEl) return;
    UI.clear(state.chatMsgsEl);
    state.chatLog.forEach(function (m) {
      state.chatMsgsEl.appendChild(UI.el("div", { class: "chat-msg" + (m.sys ? " sys" : "") }, [m.sys ? UI.el("span", { text: m.text }) : [UI.el("span", { class: "who", text: m.who + ":" }), UI.el("span", { text: " " + m.text })]]));
    });
    state.chatMsgsEl.scrollTop = state.chatMsgsEl.scrollHeight;
  }

  // ---- End match ----
  function endMatch(state) {
    if (state.ended) return;
    state.ended = true;
    if (state.timerInt) clearInterval(state.timerInt);
    if (state.clockInt) clearInterval(state.clockInt);

    var isDuel = Game.isDuel(state.match);
    var playerWon, perfect, draw = false;
    var guesses = 0;

    if (isDuel) {
      playerWon = state.match.winner === state.myId;
      draw = state.match.winner === "draw";
      guesses = state.match.attempts[state.myId] || 0;
      perfect = playerWon && guesses === 1;
    } else {
      playerWon = state.match.status === "won";
      guesses = state.match.guesses.length;
      perfect = playerWon && guesses === 1;
    }

    finalizeMatch(state, playerWon, draw, guesses, perfect);
  }

  function finalizeMatch(state, playerWon, draw, guesses, perfect) {
    if (state.finalized) return;
    state.finalized = true;
    var isDuel = Game.isDuel(state.match);

    var eloDelta = 0;
    var eloBefore = null;
    var eloAfter = null;
    if (state.cfg.mode === "multiplayer" && state.opp && state.cfg.ranked) {
      // Ranked state is settled only by the verified server match RPC. The
      // client must never invent ELO or write a result-derived profile.
      eloBefore = Store.get().ranked.elo;
    }

    var xp = 0;
    if (isDuel && draw) {
      xp = 45;
    } else if (playerWon) {
      xp = state.cfg.ranked ? 120 : 80; if (perfect) { xp += 40; }
    } else {
      xp = 30;
    }
    if (state.cfg.mode === "daily" || state.cfg.subMode === "daily") { xp += 30; }
    Store.addXp(xp);

    Store.recordMatch({
      mode: state.cfg.subMode === "daily" ? "daily" : state.cfg.mode,
      subMode: state.cfg.subMode, word: state.match.answer, won: playerWon, guesses: guesses,
      perfect: perfect, type: state.cfg.mode === "multiplayer" ? "multi" : (state.cfg.mode === "teams" ? "team" : "casual"),
      eloDelta: eloDelta
    });

    // Ranked results are written by the server settlement RPC. Client-local
    // history is for the offline shell only and is never synced as a result.

    showResult(state, {
      won: playerWon, draw: draw, guesses: guesses, perfect: perfect,
      xp: xp, eloDelta: eloDelta, oppName: state.opp ? state.opp.name : null
    });

    if (isDuel) {
      updateTurnIndicator(state);
    }

    if (draw) {
      Audio.play("lose");
    } else {
      Audio.play(playerWon ? "win" : "lose");
    }
    if (playerWon) { UI.confetti(state.cfg.victAnim === "va_fireworks" ? 140 : 90); UI.flash("rgba(244,206,123,0.4)"); }
  }

  function showResult(state, r) {
    var isDuel = Game.isDuel(state.match);
    var medalIcon = r.draw ? UI.ICON.star : (r.won ? UI.ICON.crown : UI.ICON.close);
    var titleText = r.draw ? "DRAW" : (r.won ? "VICTORY" : "DEFEAT");
    var titleCls = r.draw ? "draw" : (r.won ? "win" : "lose");
    var subText = r.draw ? "Neither player found the word!" : (r.won ? "You found the word!" : "Better luck next time");

    var guessLabel = isDuel ? (r.guesses + "/" + state.match.attemptLimits[state.myId]) : (r.guesses + "/" + state.match.maxGuesses);

    var card = UI.el("div", { class: "result-card " + (r.won ? "win" : "") }, [
      UI.el("div", { class: "result-medal", html: medalIcon }),
      UI.el("div", { class: "result-title " + titleCls, text: titleText }),
      UI.el("div", { class: "result-sub", text: subText }),
      UI.el("div", { class: "result-word", text: state.match.answer.toUpperCase() }),
      UI.el("div", { class: "result-stats" }, [
        statBlock("GUESSES", guessLabel, r.won ? "g" : (r.draw ? "draw" : "")),
        statBlock("XP", "+" + r.xp, "blue")
      ]),
      r.eloDelta ? UI.el("div", { class: "elo-delta " + (r.eloDelta >= 0 ? "up" : "down"), text: (r.eloDelta >= 0 ? "▲ +" : "▼ ") + Math.abs(r.eloDelta) + " ELO" }) : null,
      UI.el("div", { class: "result-actions" }, [
        (state.cfg && (state.cfg.mode === "daily" || state.cfg.subMode === "daily"))
          ? null
          : UI.button("PLAY AGAIN", { primary: true, onclick: function () {
              veil.remove();
              var cfg = state.cfg;
              if (state.cleanup) state.cleanup();
                        UI.pop();
              setTimeout(function () {
                if (cfg.mode === "multiplayer" && global.PlayScreen && PlayScreen.showMatchmaking) {
                  PlayScreen.showMatchmaking(cfg);
                } else {
                  global.MatchScreen.open(cfg);
                }
              }, 280);
            } }),
        UI.button("HOME", { onclick: function () { veil.remove(); exitMatch(state); } })
      ])
    ]);
    var veil = UI.veil(card, { cls: "result-veil" });
    state._resultVeil = veil;
  }

  function statBlock(label, val, cls) {
    return UI.el("div", { class: "result-stat " + (cls || "") }, [UI.el("div", { class: "rsv", text: val }), UI.el("div", { class: "rsl", text: label })]);
  }

  function restart(state) {
    if (state._resultVeil) state._resultVeil.remove();
    if (state.cleanup) state.cleanup();
    UI.pop();
    setTimeout(function () { global.MatchScreen.open(state.cfg); }, 280);
  }

  function exitMatch(state) {
    var cfg = state.cfg || {};
    if (cfg.mode === "daily" || cfg.subMode === "daily") {
      Store.patch(function (s) { s.stats.dailyLockedDay = new Date().toDateString(); });
    }
    if (state.cleanup) state.cleanup();
    UI.popAll();
    if (global.App) App.refreshHome();
  }

  function confirmExit() {
    if (!stateRef) return;
    if (stateRef.cfg.remoteMatch && !stateRef.ended) {
      UI.confirm("Forfeiting this multiplayer match will count as a loss. Are you sure you want to leave?", function () {
        Net.forfeitMatch(stateRef.matchId, function (data, error) {
          if (error) { UI.toast("Could not reach the match server.", "error"); return; }
          refreshRemoteState(stateRef);
        });
      }, { title: "FORFEIT MATCH?", yesLabel: "LEAVE" });
      return;
    }
    var isMulti = stateRef.cfg.mode === "multiplayer" && stateRef.opp;
    var isLive = stateRef && !stateRef.ended;
    if (isMulti && isLive) {
      UI.confirm("Forfeiting a multiplayer match will count as a loss and you will lose 30 ELO. Are you sure you want to leave?", function () {
        if (stateRef && !stateRef.ended) {
          if (Game.isDuel(stateRef.match)) {
            stateRef.match.winner = stateRef.oppId;
            stateRef.match.status = "lost";
          } else {
            stateRef.match.status = "lost";
          }
          endMatch(stateRef);
        }
      }, { title: "FORFEIT MATCH?", yesLabel: "LEAVE" });
    } else if (isLive) {
      var isDaily = stateRef.cfg.mode === "daily" || stateRef.cfg.subMode === "daily";
      UI.confirm(isDaily ? "Leaving now locks today's word — you can't play it again until tomorrow. Continue?" : "Leave this match? Your progress will be lost.", function () {
        if (stateRef) exitMatch(stateRef);
      }, { title: isDaily ? "LEAVE DAILY WORD?" : "LEAVE MATCH?", yesLabel: "LEAVE" });
    } else {
      exitMatch(stateRef);
    }
  }

  var stateRef = null;
  var originalOpen = open;
  function openWrap(cfg) { var st = originalOpen(cfg); stateRef = st; return st; }

  function modeTitle(cfg) {
    if (cfg.mode === "teams") return "TEAMS";
    if (cfg.mode === "multiplayer") return cfg.ranked ? "RANKED DUEL" : "CASUAL DUEL";
    if (cfg.subMode === "daily") return "DAILY WORD";
    if (cfg.subMode === "practice") return "PRACTICE";
    if (cfg.subMode === "unlimited") return "UNLIMITED";
    if (cfg.mode === "training") return "TRAINING";
    return "CLASSIC";
  }

  function modeSub(cfg) {
    if (cfg.opponent && !cfg.teams) {
      return (cfg.length + "-letter") + " · 7 chances · 4 & 3 · " + (cfg.ranked ? "RANKED" : "CASUAL");
    }
    return (cfg.length + "-letter") + " · " + (cfg.maxGuesses) + " guesses" + (cfg.ranked ? " · RANKED" : "");
  }

  function escapeHtml(s) { return (s || "").replace(/[&<>"]/g, function (c) { return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]; }); }

  global.MatchScreen = { open: openWrap };
})(window);

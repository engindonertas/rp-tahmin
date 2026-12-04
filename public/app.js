/**
 * RP Tahmin — TikTok Repost Tahmin Oyunu
 * İstemci Tarafı Uygulama ve Oyun Motoru
 */

const IS_STATIC = Boolean(window.RP_STATIC);

const state = {
  currentUser: null,
  friends: [],
  staticReposts: {},
  totalReposts: 0,
  scrapeStatus: { isScraping: false },
  soundEnabled: true,

  // Çoklu oyuncu (Party) listesi
  partyPlayers: ['Oyuncu 1', 'Oyuncu 2'],

  // Aktif oyun durumu
  game: {
    active: false,
    mode: 'solo', // 'solo' | 'party'
    maxRounds: 10,
    timerSeconds: 0,
    choiceCount: 0, // 0 = tüm seçili arkadaşlar
    currentRound: 0,
    score: 0,
    streak: 0,
    bestStreak: 0,
    correctCount: 0,
    poolFriends: [],
    poolItems: [],
    usedItemIds: new Set(),
    currentItem: null,
    currentChoices: [],
    roundAnswered: false,
    jokerFiftyUsed: false,
    hintShown: false,
    playerMode: 'video', // 'video' | 'photo' | 'embed'
    carouselIndex: 0,
    timerInterval: null,
    timeLeft: 0,
    history: [],
    // Party modu tur durumu
    partyScores: {}, // playerName -> score
    partyGuesses: {}, // playerName -> friendUniqueId
    activePartyPlayer: '',
  },
};

// ==================== WEB AUDIO SES EFEKTLERİ ====================
const sfx = {
  ctx: null,
  init() {
    if (!this.ctx) {
      const AudioCtx = window.AudioContext || window.webkitAudioContext;
      if (AudioCtx) this.ctx = new AudioCtx();
    }
  },
  playTone(freq, type = 'sine', duration = 0.15, delay = 0, vol = 0.15) {
    if (!state.soundEnabled) return;
    try {
      this.init();
      if (!this.ctx) return;
      const osc = this.ctx.createOscillator();
      const gain = this.ctx.createGain();
      osc.type = type;
      osc.frequency.setValueAtTime(freq, this.ctx.currentTime + delay);
      gain.gain.setValueAtTime(vol, this.ctx.currentTime + delay);
      gain.gain.exponentialRampToValueAtTime(
        0.001,
        this.ctx.currentTime + delay + duration
      );
      osc.connect(gain);
      gain.connect(this.ctx.destination);
      osc.start(this.ctx.currentTime + delay);
      osc.stop(this.ctx.currentTime + delay + duration);
    } catch (_) {}
  },
  correct() {
    this.playTone(523.25, 'triangle', 0.14, 0, 0.2);
    this.playTone(659.25, 'triangle', 0.14, 0.1, 0.2);
    this.playTone(783.99, 'triangle', 0.24, 0.2, 0.22);
  },
  wrong() {
    this.playTone(240, 'sawtooth', 0.18, 0, 0.16);
    this.playTone(180, 'sawtooth', 0.28, 0.15, 0.18);
  },
  click() {
    this.playTone(600, 'sine', 0.05, 0, 0.08);
  },
  tick() {
    this.playTone(880, 'sine', 0.04, 0, 0.07);
  },
  fanfare() {
    this.playTone(523.25, 'triangle', 0.15, 0, 0.2);
    this.playTone(659.25, 'triangle', 0.15, 0.12, 0.2);
    this.playTone(783.99, 'triangle', 0.15, 0.24, 0.2);
    this.playTone(1046.5, 'triangle', 0.35, 0.36, 0.24);
  },
};

// ==================== YARDIMCI FONKSİYONLAR ====================
function $(id) {
  return document.getElementById(id);
}

function showToast(msg) {
  const container = $('toastContainer');
  const el = document.createElement('div');
  el.className = 'toast';
  el.textContent = msg;
  container.appendChild(el);
  setTimeout(() => {
    el.remove();
  }, 3800);
}

async function api(path, method = 'GET', body = null) {
  try {
    const opts = { method, headers: {} };
    if (body) {
      opts.headers['Content-Type'] = 'application/json';
      opts.body = JSON.stringify(body);
    }
    const res = await fetch(path, opts);
    return await res.json();
  } catch (err) {
    return {
      ok: false,
      error: 'Yerel sunucuya bağlanılamadı. Sunucunun çalıştığından emin olun.',
    };
  }
}

function getAvatarSrc(avatarUrl) {
  if (!avatarUrl) return '';
  if (IS_STATIC) return avatarUrl;
  if (avatarUrl.startsWith('http')) {
    return `/api/media-proxy?url=${encodeURIComponent(avatarUrl)}`;
  }
  return avatarUrl;
}

function createAvatarHtml(friend, className = 'friend-avatar') {
  const initial = (friend.nickname || friend.uniqueId || '?')
    .charAt(0)
    .toUpperCase();
  const src = getAvatarSrc(friend.avatar);
  if (!src) {
    return `<div class="friend-initial">${initial}</div>`;
  }
  return `<img class="${className}" src="${src}" alt="@${friend.uniqueId}" onerror="this.outerHTML='<div class=\\'friend-initial\\'>${initial}</div>'" />`;
}

function switchView(viewId) {
  for (const id of ['viewLobby', 'viewGame', 'viewSummary']) {
    const el = $(id);
    if (id === viewId) {
      el.classList.add('active');
    } else {
      el.classList.remove('active');
    }
  }
}

// ==================== DURUM SENKRONİZASYONU ====================
let lastFriendsSignature = '';

async function loadStaticGameData() {
  try {
    const res = await fetch('game-data.json', { cache: 'no-cache' });
    if (!res.ok) throw new Error('game-data.json yüklenemedi');
    const data = await res.json();
    const friendsObj = data.friends || {};
    const repostsObj = data.reposts || {};
    state.staticReposts = repostsObj;
    state.friends = Object.values(friendsObj)
      .map((f) => {
        const list = repostsObj[f.uniqueId] || [];
        return {
          uniqueId: f.uniqueId,
          nickname: f.nickname || f.uniqueId,
          avatar: f.avatar || '',
          selected: true,
          repostCount: list.length,
        };
      })
      .sort((a, b) => b.repostCount - a.repostCount);
    state.totalReposts = state.friends.reduce((s, f) => s + f.repostCount, 0);
    renderStatsBanner();
    renderFriendsGrid();
  } catch (err) {
    showToast('Oyun verileri yüklenemedi: ' + err.message);
  }
}

function applyStaticModeUI() {
  if (!IS_STATIC) return;
  const hideSelectors = [
    '#accountBadge',
    '#stepLoginCard',
    '.scrape-controls',
    '#scrapeProgressBox',
    '#btnFetchFollowing',
    '.manual-add-bar',
    '#btnClearFriendsList',
    '.player-mode-switch',
  ];
  for (const sel of hideSelectors) {
    document.querySelectorAll(sel).forEach((el) => el.classList.add('hidden'));
  }
  const lobbyCard = $('stepLoginCard')?.nextElementSibling;
  const stepPill = lobbyCard?.querySelector('.step-pill');
  if (stepPill) stepPill.textContent = 'OYUN AYARLARI';
  const step2Pill = document.querySelector('.lobby-right .step-pill');
  if (step2Pill) step2Pill.textContent = 'ARKADAŞ HAVUZU';
}
  if (IS_STATIC) {
    renderStatsBanner();
    renderFriendsGrid();
    return;
  }
  try {
    const data = await api('/api/status');
    if (!data.ok) return;

    state.currentUser = data.currentUser;
    state.friends = data.friends || [];
    state.totalReposts = data.totalReposts || 0;
    state.scrapeStatus = data.scrapeStatus || { isScraping: false };

    renderAccountStatus();
    renderStatsBanner();
    renderScrapeProgress();

    // Arkadaş listesi değiştiyse yeniden çiz
    const sig = JSON.stringify(
      state.friends.map((f) => [
        f.uniqueId,
        f.selected,
        f.repostCount,
        f.nickname,
        f.avatar,
      ])
    );
    if (sig !== lastFriendsSignature) {
      lastFriendsSignature = sig;
      renderFriendsGrid();
    }
  } catch (_) {}
}

function renderAccountStatus() {
  const badge = $('accountBadge');
  const badgeText = $('accountBadgeText');
  const userBox = $('connectedUserBox');

  if (state.currentUser && state.currentUser.uniqueId) {
    badge.classList.add('connected');
    badge.classList.remove('disconnected');
    badgeText.textContent = `@${state.currentUser.uniqueId} Bağlı`;

    userBox.classList.remove('hidden');
    $('currentUserNickname').textContent =
      state.currentUser.nickname || state.currentUser.uniqueId;
    $('currentUserHandle').textContent = `@${state.currentUser.uniqueId}`;
    const avatarEl = $('currentUserAvatar');
    const src = getAvatarSrc(state.currentUser.avatar);
    if (src) {
      avatarEl.src = src;
    }
  } else {
    badge.classList.remove('connected');
    badge.classList.add('disconnected');
    badgeText.textContent = 'TikTok Bağlı Değil';
    userBox.classList.add('hidden');
  }
}

function renderStatsBanner() {
  const selected = state.friends.filter((f) => f.selected);
  const ready = selected.filter((f) => (f.repostCount || 0) > 0);
  const selectedRepostSum = selected.reduce(
    (acc, f) => acc + (f.repostCount || 0),
    0
  );

  $('statSelectedFriends').textContent = selected.length;
  $('statReadyFriends').textContent = ready.length;
  $('statTotalReposts').textContent = selectedRepostSum;
}

function renderScrapeProgress() {
  const box = $('scrapeProgressBox');
  const st = state.scrapeStatus;

  if (!st || (!st.isScraping && (!st.logs || st.logs.length === 0))) {
    box.classList.add('hidden');
    return;
  }

  box.classList.remove('hidden');
  const total = Math.max(1, st.totalCount || 1);
  const done = st.completedCount || 0;
  const pct = st.isScraping ? Math.min(96, Math.round((done / total) * 100)) : 100;

  $('scrapeProgressBar').style.width = `${pct}%`;

  if (st.isScraping) {
    $('btnStopScrape').classList.remove('hidden');
    if (st.mode === 'following') {
      $('scrapeProgressTitle').textContent =
        'Takip edilenler ve arkadaşlar çekiliyor...';
    } else {
      $('scrapeProgressTitle').textContent = `Repostlar çekiliyor (${done}/${total}) ${
        st.currentFriend ? '— @' + st.currentFriend : ''
      }`;
    }
  } else {
    $('btnStopScrape').classList.add('hidden');
    $('scrapeProgressTitle').textContent = 'Tarama Tamamlandı';
  }

  const logsEl = $('scrapeLogs');
  const logs = st.logs || [];
  logsEl.innerHTML = logs.map((l) => `<div>${escapeHtml(l)}</div>`).join('');
  logsEl.scrollTop = logsEl.scrollHeight;
}

function escapeHtml(str) {
  return String(str)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;');
}

// ==================== ARKADAŞ HAVUZU YÖNETİMİ ====================
function renderFriendsGrid() {
  const grid = $('friendsGrid');
  const query = ($('inputSearchFriends').value || '').trim().toLowerCase();

  const filtered = state.friends.filter((f) => {
    if (!query) return true;
    return (
      (f.uniqueId || '').toLowerCase().includes(query) ||
      (f.nickname || '').toLowerCase().includes(query)
    );
  });

  if (filtered.length === 0) {
    grid.innerHTML = `
      <div class="empty-state">
        <div class="empty-icon">👥</div>
        <h3>${
          state.friends.length === 0
            ? 'Henüz Arkadaş Eklenmedi'
            : 'Aramayla Eşleşen Arkadaş Yok'
        }</h3>
        <p>${
          state.friends.length === 0
            ? '"Takip Ettiklerimi / Arkadaşlarımı Çek" butonuna tıklayarak otomatik çekebilir veya @kullaniciadi yazarak manuel ekleyebilirsin.'
            : 'Farklı bir isim veya kullanıcı adı deneyin.'
        }</p>
      </div>
    `;
    return;
  }

  grid.innerHTML = filtered
    .map((f) => {
      const count = f.repostCount || 0;
      const badgeClass = count > 0 ? 'ready' : 'empty';
      const badgeText =
        count > 0
          ? `✅ ${count} Repost`
          : f.privateAccount
          ? '🔒 Gizli Hesap (Web Kapalı)'
          : f.lastScrapedAt
          ? 'Repost Yok'
          : 'Henüz Çekilmedi';

      return `
        <div class="friend-card ${f.selected ? 'selected' : ''}" data-uid="${escapeHtml(
        f.uniqueId
      )}">
          <div class="friend-avatar-wrap">
            ${createAvatarHtml(f)}
          </div>
          <div class="friend-info">
            <div class="friend-nick">${escapeHtml(f.nickname || f.uniqueId)}</div>
            <div class="friend-handle">@${escapeHtml(f.uniqueId)}</div>
            <span class="repost-badge ${badgeClass}">${badgeText}</span>
          </div>
          <div class="friend-actions ${IS_STATIC ? 'hidden' : ''}">
            <button class="mini-action-btn refresh" data-action="refresh" data-uid="${escapeHtml(
              f.uniqueId
            )}" title="Sadece bu arkadaşın repostlarını çek">🔄</button>
            <button class="mini-action-btn delete" data-action="delete" data-uid="${escapeHtml(
              f.uniqueId
            )}" title="Listeden kaldır">✕</button>
          </div>
        </div>
      `;
    })
    .join('');

  // Kart tıklama olayları
  grid.querySelectorAll('.friend-card').forEach((card) => {
    card.addEventListener('click', async (e) => {
      const actionBtn = e.target.closest('.mini-action-btn');
      const uid = card.getAttribute('data-uid');

      if (actionBtn) {
        e.stopPropagation();
        const action = actionBtn.getAttribute('data-action');
        if (action === 'refresh') {
          await scrapeSingleFriend(uid);
        } else if (action === 'delete') {
          await removeFriend(uid);
        }
        return;
      }

      sfx.click();
      if (IS_STATIC) {
        const f = state.friends.find((x) => x.uniqueId === uid);
        if (f) f.selected = !f.selected;
        renderStatsBanner();
        renderFriendsGrid();
        return;
      }
      await api('/api/friends/toggle', 'POST', { uniqueId: uid });
      await fetchStatus();
    });
  });
}

async function addManualFriend() {
  const input = $('inputManualUsername');
  const val = input.value.trim();
  if (!val) return;

  const res = await api('/api/friends/add', 'POST', { username: val });
  if (res.ok) {
    input.value = '';
    showToast(`${res.added.length} arkadaş listeye eklendi.`);
    await fetchStatus();
  }
}

async function scrapeSingleFriend(uniqueId) {
  const maxScrolls = parseInt($('selectScrapeDepth').value, 10) || 4;
  const res = await api('/api/reposts/scrape', 'POST', {
    uniqueId,
    maxScrolls,
  });
  if (res.ok) {
    showToast(`@${uniqueId} için repostlar çekiliyor...`);
    await fetchStatus();
  } else {
    showToast(res.error || 'İşlem başlatılamadı.');
  }
}

async function removeFriend(uniqueId) {
  await api('/api/friends/remove', 'POST', { uniqueId });
  await fetchStatus();
}

// ==================== ÇOKLU OYUNCU (PARTY) AYARLARI ====================
function renderPartySetupChips() {
  const container = $('partyPlayersChips');
  container.innerHTML = state.partyPlayers
    .map(
      (name, idx) => `
      <span class="player-chip">
        ${escapeHtml(name)}
        <button data-idx="${idx}" title="Sil">✕</button>
      </span>
    `
    )
    .join('');

  container.querySelectorAll('button').forEach((btn) => {
    btn.addEventListener('click', () => {
      const idx = parseInt(btn.getAttribute('data-idx'), 10);
      state.partyPlayers.splice(idx, 1);
      renderPartySetupChips();
    });
  });
}

// ==================== OYUN MOTORU ====================
function buildStaticPool() {
  const activeFriends = [];
  const merged = {};
  for (const f of state.friends) {
    if (!f.selected) continue;
    const list = state.staticReposts[f.uniqueId] || [];
    activeFriends.push({
      uniqueId: f.uniqueId,
      nickname: f.nickname || f.uniqueId,
      avatar: f.avatar || '',
      repostCount: list.length,
    });
    for (const raw of list) {
      if (!raw || !raw.id) continue;
      if (merged[raw.id]) {
        if (!merged[raw.id].repostedBy.includes(f.uniqueId)) {
          merged[raw.id].repostedBy.push(f.uniqueId);
        }
      } else {
        merged[raw.id] = {
          ...raw,
          repostedBy: [f.uniqueId],
          primaryFriend: f.uniqueId,
        };
      }
    }
  }
  return { friends: activeFriends, items: Object.values(merged) };
}

async function startGame() {
  let friends = [];
  let items = [];

  if (IS_STATIC) {
    const pool = buildStaticPool();
    friends = pool.friends;
    items = pool.items;
  } else {
    const res = await api('/api/game/pool');
    if (!res.ok) {
      showToast('Oyun havuzu yüklenemedi.');
      return;
    }
    friends = res.friends || [];
    items = res.items || [];
  }

  if (friends.length < 2) {
    showToast('Oyunu başlatmak için en az 2 arkadaş seçmelisiniz!');
    return;
  }

  if (items.length === 0) {
    showToast(
      'Seçili arkadaşların henüz hiç repostu çekilmemiş! Önce "Repostları Çek" butonuna tıklayın.'
    );
    return;
  }

  const g = state.game;
  g.active = true;
  g.mode = $('settingGameMode').value;
  g.maxRounds = parseInt($('settingRounds').value, 10) || 10;
  g.timerSeconds = parseInt($('settingTimer').value, 10) || 0;
  g.choiceCount = parseInt($('settingChoiceCount').value, 10) || 0;
  g.currentRound = 0;
  g.score = 0;
  g.streak = 0;
  g.bestStreak = 0;
  g.correctCount = 0;
  g.poolFriends = friends;
  g.poolItems = items;
  g.usedItemIds = new Set();
  g.history = [];

  if (g.mode === 'party') {
    if (state.partyPlayers.length === 0) {
      state.partyPlayers = ['Oyuncu 1', 'Oyuncu 2'];
    }
    g.partyScores = {};
    for (const p of state.partyPlayers) {
      g.partyScores[p] = 0;
    }
    $('partyTurnBar').classList.remove('hidden');
    $('partyLiveScoreboard').classList.remove('hidden');
  } else {
    $('partyTurnBar').classList.add('hidden');
    $('partyLiveScoreboard').classList.add('hidden');
  }

  switchView('viewGame');
  nextRound();
}

function pickBalancedRandomItem() {
  const g = state.game;
  const unused = g.poolItems.filter((item) => !g.usedItemIds.has(item.id));
  const candidatePool = unused.length > 0 ? unused : g.poolItems;

  if (candidatePool.length === 0) return null;

  // Arkadaşlar arasında dengeli dağılım:
  // Önce bu havuzda repostu bulunan arkadaşları bul, rastgele bir arkadaş seç,
  // sonra o arkadaşın repostlarından rastgele birini seç.
  const friendBuckets = {};
  for (const item of candidatePool) {
    const owners = item.repostedBy || [item.primaryFriend];
    for (const fId of owners) {
      if (!friendBuckets[fId]) friendBuckets[fId] = [];
      friendBuckets[fId].push(item);
    }
  }

  const availableFriendIds = Object.keys(friendBuckets);
  const chosenFriendId =
    availableFriendIds[Math.floor(Math.random() * availableFriendIds.length)];
  const bucket = friendBuckets[chosenFriendId];
  const chosenItem = bucket[Math.floor(Math.random() * bucket.length)];

  g.usedItemIds.add(chosenItem.id);
  return chosenItem;
}

function buildRoundChoices(item) {
  const g = state.game;
  const allFriends = [...g.poolFriends];

  if (g.choiceCount <= 0 || allFriends.length <= g.choiceCount) {
    return allFriends;
  }

  const correctSet = new Set(item.repostedBy || [item.primaryFriend]);
  const correctFriends = allFriends.filter((f) => correctSet.has(f.uniqueId));
  const primaryCorrect =
    correctFriends[Math.floor(Math.random() * correctFriends.length)] ||
    allFriends[0];

  const others = allFriends.filter((f) => f.uniqueId !== primaryCorrect.uniqueId);
  shuffleArray(others);

  const selected = [primaryCorrect, ...others.slice(0, g.choiceCount - 1)];
  shuffleArray(selected);
  return selected;
}

function shuffleArray(arr) {
  for (let i = arr.length - 1; i > 0; i--) {
    const j = Math.floor(Math.random() * (i + 1));
    [arr[i], arr[j]] = [arr[j], arr[i]];
  }
}

function nextRound() {
  const g = state.game;
  stopRoundTimer();

  const totalAvailable = g.poolItems.length;
  const effectiveMax =
    g.maxRounds >= 999 ? totalAvailable : Math.min(g.maxRounds, totalAvailable);

  if (g.currentRound >= effectiveMax) {
    finishGame();
    return;
  }

  const finalItem = pickBalancedRandomItem();
  if (!finalItem) {
    finishGame();
    return;
  }

  g.currentRound++;
  g.currentItem = finalItem;
  g.currentChoices = buildRoundChoices(finalItem);
  g.roundAnswered = false;
  g.jokerFiftyUsed = false;
  g.hintShown = false;
  g.carouselIndex = 0;

  // Party modu sıfırlama
  if (g.mode === 'party') {
    g.partyGuesses = {};
    g.activePartyPlayer = state.partyPlayers[0] || '';
    renderPartyTurnBar();
    renderPartyScoreboard();
  }

  // HUD Güncelle
  $('hudRound').textContent =
    g.maxRounds >= 999
      ? `${g.currentRound}`
      : `${g.currentRound} / ${effectiveMax}`;
  $('hudScore').textContent = g.score;
  $('hudStreak').textContent = `🔥 ${g.streak}`;

  // Joker & Sonuç kutularını sıfırla
  $('btnJokerFifty').disabled = false;
  $('btnJokerHint').disabled = false;
  $('videoHintOverlay').classList.add('hidden');
  $('roundResultBox').classList.add('hidden');
  $('btnOpenOnTikTok').href =
    finalItem.permalink || `https://www.tiktok.com/embed/v2/${finalItem.id}`;

  renderChoicesGrid();
  loadRoundMedia(finalItem);

  if (g.timerSeconds > 0) {
    startRoundTimer(g.timerSeconds);
  } else {
    $('hudTimerBox').classList.add('hidden');
  }
}

// ==================== MEDYA OYNATICI (VİDEO / FOTO / EMBED) ====================
function stopAllMedia() {
  const video = $('repostVideo');
  video.pause();
  video.removeAttribute('src');
  video.load();

  const audio = $('carouselAudio');
  audio.pause();
  audio.removeAttribute('src');

  const iframe = $('tiktokEmbedIframe');
  iframe.src = 'about:blank';
}

function loadRoundMedia(item) {
  stopAllMedia();

  const g = state.game;
  const hasDirectVideo =
    item.video && (item.video.playAddr || item.video.downloadAddr);

  if (item.isPhotoPost && item.images && item.images.length > 0) {
    g.playerMode = 'photo';
  } else if (hasDirectVideo) {
    g.playerMode = 'video';
  } else {
    g.playerMode = 'embed';
  }

  applyPlayerMode();
}

function applyPlayerMode() {
  const g = state.game;
  const item = g.currentItem;
  if (!item) return;

  const videoStage = $('customVideoContainer');
  const photoStage = $('photoCarouselContainer');
  const embedStage = $('embedIframeContainer');

  videoStage.classList.add('hidden');
  photoStage.classList.add('hidden');
  embedStage.classList.add('hidden');

  if (g.playerMode === 'video') {
    videoStage.classList.remove('hidden');
    const video = $('repostVideo');
    const loadingOverlay = $('videoLoadingOverlay');
    const playOverlay = $('videoPlayOverlay');

    loadingOverlay.classList.remove('hidden');
    playOverlay.classList.add('hidden');

    const streamUrl = `/api/video-proxy?id=${encodeURIComponent(
      item.id
    )}&friend=${encodeURIComponent(item.primaryFriend || '')}`;
    video.src = streamUrl;

    video.onloadeddata = () => {
      loadingOverlay.classList.add('hidden');
      video.play().catch(() => {
        playOverlay.classList.remove('hidden');
      });
    };

    video.onerror = () => {
      // Doğrudan akış süresi dolmuşsa otomatik olarak TikTok Resmi Embed oynatıcısına geç
      if (g.playerMode === 'video') {
        g.playerMode = 'embed';
        applyPlayerMode();
      }
    };
  } else if (g.playerMode === 'photo') {
    photoStage.classList.remove('hidden');
    renderCarouselPhoto();
    if (item.music && item.music.playUrl) {
      const audio = $('carouselAudio');
      audio.src = `/api/media-proxy?url=${encodeURIComponent(
        item.music.playUrl
      )}`;
      audio.play().catch(() => {});
    }
  } else {
    embedStage.classList.remove('hidden');
    const iframe = $('tiktokEmbedIframe');
    iframe.src = `https://www.tiktok.com/player/v1/${encodeURIComponent(
      item.id
    )}?autoplay=1&loop=1&description=0&music_info=0&rel=0`;
  }
}

function renderCarouselPhoto() {
  const g = state.game;
  const item = g.currentItem;
  if (!item || !item.images || item.images.length === 0) return;

  const imgs = item.images;
  g.carouselIndex = (g.carouselIndex + imgs.length) % imgs.length;
  const rawUrl = imgs[g.carouselIndex];
  $('carouselImage').src = `/api/media-proxy?url=${encodeURIComponent(rawUrl)}`;
  $('carouselCounter').textContent = `${g.carouselIndex + 1} / ${imgs.length}`;
}

// ==================== SEÇENEKLER VE TAHMİN MANTIĞI ====================
function renderChoicesGrid() {
  const g = state.game;
  const grid = $('choicesGrid');

  grid.innerHTML = g.currentChoices
    .map((friend) => {
      // Party modunda bu arkadaşı seçen oyuncuları etiket olarak göster
      const guessingPlayers = [];
      if (g.mode === 'party') {
        for (const [pName, fUid] of Object.entries(g.partyGuesses)) {
          if (fUid === friend.uniqueId) {
            guessingPlayers.push(pName);
          }
        }
      }

      return `
        <div class="choice-card" id="choice-${escapeHtml(
          friend.uniqueId
        )}" data-uid="${escapeHtml(friend.uniqueId)}">
          ${createAvatarHtml(friend, 'choice-avatar')}
          <div class="choice-info">
            <div class="choice-nick">${escapeHtml(
              friend.nickname || friend.uniqueId
            )}</div>
            <div class="choice-handle">@${escapeHtml(friend.uniqueId)}</div>
            ${
              guessingPlayers.length > 0
                ? `<div class="choice-guesses-badges">
                    ${guessingPlayers
                      .map(
                        (p) =>
                          `<span class="guess-player-tag">${escapeHtml(p)}</span>`
                      )
                      .join('')}
                   </div>`
                : ''
            }
          </div>
        </div>
      `;
    })
    .join('');

  grid.querySelectorAll('.choice-card').forEach((card) => {
    card.addEventListener('click', () => {
      if (g.roundAnswered) return;
      const uid = card.getAttribute('data-uid');
      onChoiceClicked(uid);
    });
  });
}

function onChoiceClicked(guessedUniqueId) {
  const g = state.game;
  if (g.roundAnswered) return;

  if (g.mode === 'party') {
    if (!g.activePartyPlayer) return;
    sfx.click();
    g.partyGuesses[g.activePartyPlayer] = guessedUniqueId;

    // Sıradaki tahmin yapmamış oyuncuya otomatik geç
    const nextUnanswered = state.partyPlayers.find((p) => !g.partyGuesses[p]);
    if (nextUnanswered) {
      g.activePartyPlayer = nextUnanswered;
    }

    renderPartyTurnBar();
    renderChoicesGrid();
    return;
  }

  // SOLO / TEK TIKLA TAHMİN MODU
  revealRoundResult(guessedUniqueId);
}

function renderPartyTurnBar() {
  const g = state.game;
  const container = $('partyActivePlayers');
  container.innerHTML = state.partyPlayers
    .map((p) => {
      const isActive = g.activePartyPlayer === p;
      const guessed = g.partyGuesses[p];
      return `
        <button class="party-player-btn ${isActive ? 'active' : ''} ${
        guessed ? 'guessed' : ''
      }" data-player="${escapeHtml(p)}">
          ${escapeHtml(p)} ${guessed ? `(@${escapeHtml(guessed)})` : '❔'}
        </button>
      `;
    })
    .join('');

  container.querySelectorAll('.party-player-btn').forEach((btn) => {
    btn.addEventListener('click', () => {
      g.activePartyPlayer = btn.getAttribute('data-player');
      renderPartyTurnBar();
    });
  });
}

function renderPartyScoreboard() {
  const g = state.game;
  const sorted = Object.entries(g.partyScores).sort((a, b) => b[1] - a[1]);
  $('partyScoreList').innerHTML = sorted
    .map(
      ([name, sc], idx) => `
      <div class="score-row">
        <span>#${idx + 1} ${escapeHtml(name)}</span>
        <strong>${sc} Puan</strong>
      </div>
    `
    )
    .join('');
}

function revealRoundResult(soloGuessedId = null) {
  const g = state.game;
  if (g.roundAnswered) return;
  g.roundAnswered = true;
  stopRoundTimer();

  const item = g.currentItem;
  const correctList = item.repostedBy || [item.primaryFriend];
  const correctSet = new Set(correctList);

  // Kartları renklendir
  document.querySelectorAll('.choice-card').forEach((card) => {
    const uid = card.getAttribute('data-uid');
    card.classList.add('disabled');
    if (correctSet.has(uid)) {
      card.classList.add('correct');
    } else if (uid === soloGuessedId) {
      card.classList.add('wrong');
    }
  });

  // İpucu bilgisini de aç
  showHintOverlay();

  const reposterLabels = correctList
    .map((uid) => {
      const f = g.poolFriends.find((x) => x.uniqueId === uid);
      return f && f.nickname && f.nickname !== uid
        ? `${f.nickname} (@${uid})`
        : `@${uid}`;
    })
    .join(' ve ');

  let isWin = false;

  if (g.mode === 'party') {
    const winners = [];
    for (const [player, guessUid] of Object.entries(g.partyGuesses)) {
      if (correctSet.has(guessUid)) {
        g.partyScores[player] = (g.partyScores[player] || 0) + 100;
        winners.push(player);
      }
    }
    isWin = winners.length > 0;
    if (isWin) {
      sfx.correct();
      g.correctCount++;
      g.score += winners.length * 100;
      $('resultIcon').textContent = '🎉';
      $('resultHeadline').textContent = `Doğru Bilenler: ${winners.join(', ')}!`;
    } else {
      sfx.wrong();
      $('resultIcon').textContent = '😅';
      $('resultHeadline').textContent = 'Kimse Doğru Tahmin Edemedi!';
    }
    renderPartyScoreboard();
  } else {
    isWin = soloGuessedId != null && correctSet.has(soloGuessedId);
    if (isWin) {
      sfx.correct();
      g.streak++;
      if (g.streak > g.bestStreak) g.bestStreak = g.streak;
      g.correctCount++;
      const timeBonus = g.timerSeconds > 0 ? g.timeLeft * 2 : 0;
      const streakBonus = Math.min(100, (g.streak - 1) * 20);
      const earned = 100 + timeBonus + streakBonus;
      g.score += earned;

      $('resultIcon').textContent = '🎯';
      $('resultHeadline').textContent = `Doğru Tahmin! (+${earned} Puan)`;
    } else {
      sfx.wrong();
      g.streak = 0;
      $('resultIcon').textContent = soloGuessedId ? '❌' : '⏰';
      $('resultHeadline').textContent = soloGuessedId
        ? 'Yanlış Tahmin!'
        : 'Süre Doldu!';
    }
  }

  $('hudScore').textContent = g.score;
  $('hudStreak').textContent = `🔥 ${g.streak}`;
  $('resultSubline').textContent =
    correctList.length > 1
      ? `Bu videoyu hem ${reposterLabels} repostlamış!`
      : `Bu videoyu ${reposterLabels} repostlamıştı.`;

  $('roundResultBox').classList.remove('hidden');

  g.history.push({
    round: g.currentRound,
    item,
    reposterLabels,
    isWin,
  });
}

// ==================== JOKERLER VE ZAMANLAYICI ====================
function useFiftyFiftyJoker() {
  const g = state.game;
  if (g.roundAnswered || g.jokerFiftyUsed) return;

  const correctSet = new Set(
    g.currentItem.repostedBy || [g.currentItem.primaryFriend]
  );
  const wrongCards = Array.from(document.querySelectorAll('.choice-card')).filter(
    (card) => !correctSet.has(card.getAttribute('data-uid'))
  );

  if (wrongCards.length <= 1) {
    showToast('Elenecek yeterli yanlış şık yok.');
    return;
  }

  shuffleArray(wrongCards);
  const toEliminate = Math.max(1, Math.floor(wrongCards.length / 2));
  for (let i = 0; i < toEliminate; i++) {
    wrongCards[i].classList.add('eliminated');
  }

  g.jokerFiftyUsed = true;
  $('btnJokerFifty').disabled = true;
  sfx.click();
}

function showHintOverlay() {
  const g = state.game;
  const item = g.currentItem;
  if (!item) return;

  const author =
    item.author && item.author.uniqueId
      ? `@${item.author.uniqueId} (${item.author.nickname || ''})`
      : 'Orijinal İçerik';
  $('hintAuthor').textContent = `Orijinal Üretici: ${author}`;
  $('hintDesc').textContent = item.desc || '(Açıklama bulunmuyor)';
  $('videoHintOverlay').classList.remove('hidden');
  $('btnJokerHint').disabled = true;
}

function startRoundTimer(seconds) {
  const g = state.game;
  g.timeLeft = seconds;
  const box = $('hudTimerBox');
  const valEl = $('hudTimerValue');

  box.classList.remove('hidden', 'urgent');
  valEl.textContent = g.timeLeft;

  g.timerInterval = setInterval(() => {
    g.timeLeft--;
    valEl.textContent = Math.max(0, g.timeLeft);

    if (g.timeLeft <= 5 && g.timeLeft > 0) {
      box.classList.add('urgent');
      sfx.tick();
    }

    if (g.timeLeft <= 0) {
      stopRoundTimer();
      revealRoundResult(null);
    }
  }, 1000);
}

function stopRoundTimer() {
  const g = state.game;
  if (g.timerInterval) {
    clearInterval(g.timerInterval);
    g.timerInterval = null;
  }
}

// ==================== OYUN SONU ÖZETİ ====================
function finishGame() {
  stopRoundTimer();
  stopAllMedia();
  sfx.fanfare();

  const g = state.game;
  g.active = false;

  $('sumTotalScore').textContent = g.score;
  $('sumCorrectCount').textContent = `${g.correctCount} / ${g.history.length}`;
  $('sumBestStreak').textContent = `🔥 ${g.bestStreak}`;

  if (g.mode === 'party') {
    $('summaryPartyLeaderboard').classList.remove('hidden');
    const sorted = Object.entries(g.partyScores).sort((a, b) => b[1] - a[1]);
    $('summaryPartyList').innerHTML = sorted
      .map(
        ([name, sc], idx) => `
        <div class="score-row">
          <span>${idx === 0 ? '👑' : `#${idx + 1}`} ${escapeHtml(name)}</span>
          <strong>${sc} Puan</strong>
        </div>
      `
      )
      .join('');
  } else {
    $('summaryPartyLeaderboard').classList.add('hidden');
  }

  $('roundHistoryList').innerHTML = g.history
    .map(
      (h) => `
      <div class="history-item">
        <div class="history-item-left">
          <div class="history-badge ${h.isWin ? 'win' : 'loss'}">
            ${h.isWin ? '✓' : '✕'}
          </div>
          <div class="history-meta">
            <div class="history-reposter">Tur ${h.round}: ${escapeHtml(
        h.reposterLabels
      )}</div>
            <div class="history-desc">${escapeHtml(
              h.item.desc || 'Açıklamasız repost'
            )}</div>
          </div>
        </div>
        <a href="${escapeHtml(
          h.item.permalink || `https://www.tiktok.com/embed/v2/${h.item.id}`
        )}" target="_blank" rel="noopener" class="btn btn-ghost btn-xs">
          TikTok'ta Gör ↗
        </a>
      </div>
    `
    )
    .join('');

  switchView('viewSummary');
}

// ==================== OLAY DİNLEYİCİLERİ (EVENT LISTENERS) ====================
window.addEventListener('DOMContentLoaded', () => {
  if (IS_STATIC) {
    applyStaticModeUI();
    loadStaticGameData();
  } else {
    // İlk durum yüklemesi ve periyodik yoklama
    fetchStatus();
    setInterval(fetchStatus, 2000);
  }

  // Ses aç/kapat
  $('btnSoundToggle').addEventListener('click', () => {
    state.soundEnabled = !state.soundEnabled;
    $('btnSoundToggle').textContent = state.soundEnabled ? '🔊' : '🔇';
  });

  // Lobiye dönüş logo tıklaması
  $('brandLogo').addEventListener('click', () => {
    stopRoundTimer();
    stopAllMedia();
    switchView('viewLobby');
  });

  // TikTok Bağlantı butonları
  $('btnOpenTikTok').addEventListener('click', () => {
    openBrowserModal();
  });

  // Uygulama İçi Canlı TikTok Tarayıcı Modalı Olayları
  setupBrowserModalEvents();

  $('btnCheckAuth').addEventListener('click', async () => {
    showToast('TikTok oturumu kontrol ediliyor...');
    const res = await api('/api/auth/check', 'POST');
    if (res.isLoggedIn && res.currentUser) {
      showToast(`Hoş geldin @${res.currentUser.uniqueId}!`);
    } else {
      showToast('Henüz giriş algılanmadı. Açılan tarayıcıdan giriş yapın.');
    }
    await fetchStatus();
  });

  $('btnLogout').addEventListener('click', async () => {
    await api('/api/auth/logout', 'POST');
    showToast('Oturum sıfırlandı.');
    await fetchStatus();
  });

  // Takip edilenleri çek
  $('btnFetchFollowing').addEventListener('click', async () => {
    const res = await api('/api/friends/fetch-following', 'POST');
    showToast(res.message || res.error || 'İşlem başlatıldı.');
    await fetchStatus();
  });

  // Manuel arkadaş ekleme
  $('btnAddManualFriend').addEventListener('click', addManualFriend);
  $('inputManualUsername').addEventListener('keydown', (e) => {
    if (e.key === 'Enter') addManualFriend();
  });

  // Arama ve toplu seçim
  $('inputSearchFriends').addEventListener('input', renderFriendsGrid);

  $('btnSelectAllFriends').addEventListener('click', async () => {
    if (IS_STATIC) {
      state.friends.forEach((f) => (f.selected = true));
      renderStatsBanner();
      renderFriendsGrid();
      return;
    }
    await api('/api/friends/toggle', 'POST', { all: true });
    await fetchStatus();
  });

  $('btnDeselectAllFriends').addEventListener('click', async () => {
    if (IS_STATIC) {
      state.friends.forEach((f) => (f.selected = false));
      renderStatsBanner();
      renderFriendsGrid();
      return;
    }
    await api('/api/friends/toggle', 'POST', { all: false });
    await fetchStatus();
  });

  $('btnClearFriendsList').addEventListener('click', async () => {
    await api('/api/friends/clear', 'POST');
    showToast('Arkadaş listesi sıfırlandı.');
    await fetchStatus();
  });

  $('btnSelectReadyFriends').addEventListener('click', async () => {
    if (IS_STATIC) {
      state.friends.forEach((f) => (f.selected = (f.repostCount || 0) > 0));
      renderStatsBanner();
      renderFriendsGrid();
      return;
    }
    for (const f of state.friends) {
      const shouldSelect = (f.repostCount || 0) > 0;
      if (f.selected !== shouldSelect) {
        await api('/api/friends/toggle', 'POST', {
          uniqueId: f.uniqueId,
          selected: shouldSelect,
        });
      }
    }
    await fetchStatus();
  });

  // Repost çekme butonları
  $('btnScrapeMissing').addEventListener('click', async () => {
    const maxScrolls = parseInt($('selectScrapeDepth').value, 10) || 4;
    const res = await api('/api/reposts/scrape', 'POST', {
      onlyUnscraped: true,
      maxScrolls,
    });
    showToast(res.message || res.error);
    await fetchStatus();
  });

  $('btnScrapeAllSelected').addEventListener('click', async () => {
    const maxScrolls = parseInt($('selectScrapeDepth').value, 10) || 4;
    const res = await api('/api/reposts/scrape', 'POST', {
      onlyUnscraped: false,
      maxScrolls,
    });
    showToast(res.message || res.error);
    await fetchStatus();
  });

  $('btnStopScrape').addEventListener('click', async () => {
    await api('/api/reposts/stop', 'POST');
    await fetchStatus();
  });

  // Oyun modu seçimi (Solo vs Party)
  $('settingGameMode').addEventListener('change', (e) => {
    if (e.target.value === 'party') {
      $('partyPlayersSetup').classList.remove('hidden');
      renderPartySetupChips();
    } else {
      $('partyPlayersSetup').classList.add('hidden');
    }
  });

  $('btnAddPartyPlayer').addEventListener('click', () => {
    const inp = $('inputPartyPlayer');
    const name = inp.value.trim();
    if (!name) return;
    if (!state.partyPlayers.includes(name)) {
      state.partyPlayers.push(name);
    }
    inp.value = '';
    renderPartySetupChips();
  });

  $('inputPartyPlayer').addEventListener('keydown', (e) => {
    if (e.key === 'Enter') $('btnAddPartyPlayer').click();
  });

  // Oyunu Başlat
  $('btnStartGame').addEventListener('click', startGame);

  // Oyun içi kontroller
  $('btnExitToLobby').addEventListener('click', () => {
    stopRoundTimer();
    stopAllMedia();
    switchView('viewLobby');
  });

  $('btnSwitchPlayerMode').addEventListener('click', () => {
    const g = state.game;
    g.playerMode = g.playerMode === 'embed' ? 'video' : 'embed';
    stopAllMedia();
    applyPlayerMode();
  });

  // Özel video kontrolleri
  const video = $('repostVideo');
  $('btnVideoPlayPause').addEventListener('click', () => {
    if (video.paused) {
      video.play();
    } else {
      video.pause();
    }
  });

  video.addEventListener('click', () => {
    if (video.paused) {
      video.play();
    } else {
      video.pause();
    }
  });

  video.addEventListener('play', () => {
    $('btnVideoPlayPause').textContent = '⏸';
    $('videoPlayOverlay').classList.add('hidden');
  });

  video.addEventListener('pause', () => {
    $('btnVideoPlayPause').textContent = '▶';
  });

  video.addEventListener('timeupdate', () => {
    if (video.duration) {
      $('videoProgress').value = Math.round(
        (video.currentTime / video.duration) * 100
      );
    }
  });

  $('videoProgress').addEventListener('input', (e) => {
    if (video.duration) {
      video.currentTime = (e.target.value / 100) * video.duration;
    }
  });

  $('btnVideoMute').addEventListener('click', () => {
    video.muted = !video.muted;
    $('btnVideoMute').textContent = video.muted ? '🔇' : '🔊';
  });

  $('videoPlayOverlay').addEventListener('click', () => {
    video.play();
  });

  // Fotoğraf karuseli kontrolleri
  $('btnPrevPhoto').addEventListener('click', () => {
    state.game.carouselIndex--;
    renderCarouselPhoto();
  });

  $('btnNextPhoto').addEventListener('click', () => {
    state.game.carouselIndex++;
    renderCarouselPhoto();
  });

  // Jokerler & Sonraki tur
  $('btnJokerFifty').addEventListener('click', useFiftyFiftyJoker);
  $('btnJokerHint').addEventListener('click', showHintOverlay);
  $('btnRevealPartyAnswer').addEventListener('click', () =>
    revealRoundResult(null)
  );
  $('btnNextRound').addEventListener('click', nextRound);

  // Özet ekranı butonları
  $('btnPlayAgain').addEventListener('click', startGame);
  $('btnBackToLobbyFromSummary').addEventListener('click', () => {
    switchView('viewLobby');
  });
});

// ==================== UYGULAMA İÇİ CANLI TIKTOK TARAYICISI ====================
const bmState = {
  open: false,
  polling: false,
  width: 1150,
  height: 820,
  isDragging: false,
  lastMoveTime: 0,
};

async function openBrowserModal() {
  bmState.open = true;
  $('browserModal').classList.remove('hidden');
  $('bmLoading').classList.remove('hidden');
  await api('/api/auth/open', 'POST');
  pollBrowserScreenLoop();
}

function closeBrowserModal() {
  bmState.open = false;
  $('browserModal').classList.add('hidden');
  fetchStatus();
}

async function pollBrowserScreenLoop() {
  if (bmState.polling) return;
  bmState.polling = true;
  let navigatedInitial = false;

  while (bmState.open) {
    try {
      const res = await api('/api/browser/view');
      if (res.ok) {
        if (
          !navigatedInitial &&
          (!res.url || !res.url.includes('tiktok.com'))
        ) {
          navigatedInitial = true;
          await api('/api/browser/input', 'POST', {
            action: 'navigate',
            url: 'https://www.tiktok.com/login',
          });
        }
        if (res.screenshot) {
          $('browserScreenImg').src = `data:image/jpeg;base64,${res.screenshot}`;
          $('bmLoading').classList.add('hidden');
        }
        bmState.width = res.width || 1150;
        bmState.height = res.height || 820;
        if (res.url) {
          $('bmCurrentUrl').textContent = res.url;
        }
        if (res.currentUser && res.currentUser.uniqueId) {
          showToast(`🎉 TikTok Girişi Başarılı: @${res.currentUser.uniqueId}`);
          closeBrowserModal();
          break;
        }
      }
    } catch (_) {}
    await new Promise((r) => setTimeout(r, 380));
  }

  bmState.polling = false;
}

function getRemoteCoords(e) {
  const img = $('browserScreenImg');
  const rect = img.getBoundingClientRect();
  const rw = bmState.width || img.naturalWidth || 1150;
  const rh = bmState.height || img.naturalHeight || 820;
  if (!rect.width || !rect.height) return { x: 0, y: 0 };

  const scale = Math.min(rect.width / rw, rect.height / rh);
  const displayW = rw * scale;
  const displayH = rh * scale;
  const offsetX = (rect.width - displayW) / 2;
  const offsetY = (rect.height - displayH) / 2;

  const x = Math.round(((e.clientX - rect.left - offsetX) / displayW) * rw);
  const y = Math.round(((e.clientY - rect.top - offsetY) / displayH) * rh);
  return {
    x: Math.max(0, Math.min(rw, x)),
    y: Math.max(0, Math.min(rh, y)),
  };
}

function setupBrowserModalEvents() {
  $('btnBmClose').addEventListener('click', closeBrowserModal);

  $('btnBmQrLogin').addEventListener('click', async () => {
    $('bmLoading').classList.remove('hidden');
    await api('/api/browser/input', 'POST', {
      action: 'navigate',
      url: 'https://www.tiktok.com/login/qrcode',
    });
  });

  $('btnBmEmailLogin').addEventListener('click', async () => {
    $('bmLoading').classList.remove('hidden');
    await api('/api/browser/input', 'POST', {
      action: 'navigate',
      url: 'https://www.tiktok.com/login/phone-or-email/email',
    });
  });

  $('btnBmVerify').addEventListener('click', async () => {
    showToast('Oturum doğrulanıyor...');
    const res = await api('/api/auth/check', 'POST');
    if (res.isLoggedIn && res.currentUser) {
      showToast(`🎉 Giriş doğrulandı: @${res.currentUser.uniqueId}`);
      closeBrowserModal();
    } else {
      showToast('Henüz giriş tamamlanmadı. Ekrandan giriş yapın.');
    }
  });

  $('btnBmSendText').addEventListener('click', async () => {
    const inp = $('inputBmText');
    const txt = inp.value;
    if (!txt) return;
    await api('/api/browser/input', 'POST', { action: 'text', text: txt });
    inp.value = '';
  });

  $('inputBmText').addEventListener('keydown', async (e) => {
    if (e.key === 'Enter') {
      e.preventDefault();
      $('btnBmSendText').click();
    }
  });

  $('btnBmBackspace').addEventListener('click', async () => {
    await api('/api/browser/input', 'POST', {
      action: 'key',
      key: 'Backspace',
    });
  });

  $('btnBmEnter').addEventListener('click', async () => {
    await api('/api/browser/input', 'POST', { action: 'key', key: 'Enter' });
  });

  const img = $('browserScreenImg');
  const wrap = $('browserViewportWrap');

  img.addEventListener('mousedown', async (e) => {
    e.preventDefault();
    wrap.focus();
    bmState.isDragging = true;
    const { x, y } = getRemoteCoords(e);
    await api('/api/browser/input', 'POST', { action: 'mousedown', x, y });
  });

  window.addEventListener('mousemove', async (e) => {
    if (!bmState.open || !bmState.isDragging) return;
    const now = Date.now();
    if (now - bmState.lastMoveTime < 75) return;
    bmState.lastMoveTime = now;
    const { x, y } = getRemoteCoords(e);
    await api('/api/browser/input', 'POST', { action: 'mousemove', x, y });
  });

  window.addEventListener('mouseup', async (e) => {
    if (!bmState.open || !bmState.isDragging) return;
    bmState.isDragging = false;
    const { x, y } = getRemoteCoords(e);
    await api('/api/browser/input', 'POST', { action: 'mouseup', x, y });
  });

  img.addEventListener(
    'wheel',
    async (e) => {
      e.preventDefault();
      const { x, y } = getRemoteCoords(e);
      await api('/api/browser/input', 'POST', {
        action: 'wheel',
        x,
        y,
        deltaX: e.deltaX,
        deltaY: e.deltaY,
      });
    },
    { passive: false }
  );

  wrap.addEventListener('keydown', async (e) => {
    if (!bmState.open) return;
    if (document.activeElement === $('inputBmText')) return;
    if (e.ctrlKey || e.altKey || e.metaKey) return;
    e.preventDefault();
    await api('/api/browser/input', 'POST', { action: 'key', key: e.key });
  });
}

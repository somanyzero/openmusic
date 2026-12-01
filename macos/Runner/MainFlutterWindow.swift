import Cocoa
import FlutterMacOS
import WebKit

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    AppDelegate.preloadSqliteFramework()
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    OwlSonicStorageChannel.register(
      with: flutterViewController.engine.binaryMessenger)
    OwlSonicWebAuthChannel.register(
      with: flutterViewController.engine.binaryMessenger,
      parentWindow: self)

    super.awakeFromNib()
  }
}

/// `owlsonic/storage`: free space of the volume holding a path, so offline
/// downloads never fill the disk.
enum OwlSonicStorageChannel {
  static func register(with messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "owlsonic/storage", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      guard call.method == "freeBytes",
            let path = (call.arguments as? [String: Any])?["path"] as? String else {
        result(FlutterMethodNotImplemented)
        return
      }
      let url = URL(fileURLWithPath: path)
      do {
        let values = try url.resourceValues(forKeys: [
          .volumeAvailableCapacityForImportantUsageKey,
          .volumeAvailableCapacityKey,
        ])
        if let important = values.volumeAvailableCapacityForImportantUsage {
          result(NSNumber(value: important))
        } else if let available = values.volumeAvailableCapacity {
          result(NSNumber(value: available))
        } else {
          result(nil)
        }
      } catch {
        result(nil)
      }
    }
  }
}

enum OwlSonicWebAuthChannel {
  private static var activeSession: NativeWebAuthSession?
  private static var activeHarvester: OffscreenSpotifyHarvester?

  static let safariUserAgent =
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_5) "
    + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15"

  static func register(with messenger: FlutterBinaryMessenger, parentWindow: NSWindow?) {
    let channel = FlutterMethodChannel(
      name: "owlsonic/native_web_auth",
      binaryMessenger: messenger
    )
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "authenticate":
        guard let args = call.arguments as? [String: Any],
              let provider = args["provider"] as? String,
              let urlString = args["url"] as? String,
              let url = URL(string: urlString) else {
          result(FlutterMethodNotImplemented)
          return
        }
        let title = (args["title"] as? String) ?? "Sign in"
        DispatchQueue.main.async {
          activeSession?.cancelAndClose()
          let session = NativeWebAuthSession(
            provider: provider,
            initialURL: url,
            windowTitle: title,
            parentWindow: parentWindow
          ) { payload in
            activeSession = nil
            result(payload)
          }
          activeSession = session
          session.present()
        }

      case "spotifyOverview":
        guard let args = call.arguments as? [String: Any],
              let spDc = args["spDc"] as? String,
              !spDc.isEmpty else {
          result(nil)
          return
        }
        DispatchQueue.main.async {
          activeHarvester?.cancel()
          let harvester = OffscreenSpotifyHarvester(
            spDc: spDc,
            mode: .overviewOnly
          ) { payload in
            activeHarvester = nil
            result(payload)
          }
          activeHarvester = harvester
          harvester.start()
        }

      case "spotifyHarvestCatalog":
        guard let args = call.arguments as? [String: Any],
              let spDc = args["spDc"] as? String,
              !spDc.isEmpty else {
          result(nil)
          return
        }
        let includeLikes = (args["includeLikes"] as? Bool) ?? false
        let playlistIds = (args["playlistIds"] as? [String]) ?? []
        DispatchQueue.main.async {
          activeHarvester?.cancel()
          let harvester = OffscreenSpotifyHarvester(
            spDc: spDc,
            mode: .catalog(includeLikes: includeLikes, playlistIds: playlistIds)
          ) { payload in
            activeHarvester = nil
            result(payload)
          }
          activeHarvester = harvester
          harvester.start()
        }

      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  /// Hooks both `window.fetch` and `XMLHttpRequest` inside `open.spotify.com`
  /// to capture the latest `Bearer` token (any prefix), `client-token`, exact
  /// Pathfinder endpoint (`/v1/query` or `/v2/query`), live `sha256Hash`es, and
  /// parsed Pathfinder responses (`profileAttributes`, `libraryV3`,
  /// `fetchLibraryTracks`, `fetchPlaylist`).
  static let spotifyInspectorScript: String = """
  (function() {
    if (window.__owlInspectorInstalled) return;
    window.__owlInspectorInstalled = true;
    window.__owlBearer = '';
    window.__owlClientToken = '';
    window.__owlPathfinderUrl = 'https://api-partner.spotify.com/pathfinder/v2/query';
    window.__owlHashes = {};
    window.__owlExtensions = {};
    window.__owlResponses = {};

    function recordHeader(k, v) {
      if (!k || !v) return;
      var lk = String(k).toLowerCase();
      var sv = String(v).trim();
      if (lk === 'authorization' && sv.toLowerCase().indexOf('bearer ') === 0 && sv.length > 25) {
        window.__owlBearer = sv.slice(7).trim();
      } else if (lk === 'client-token' && sv.length > 10) {
        window.__owlClientToken = sv;
      }
    }

    function scanHeaders(h) {
      if (!h) return;
      try {
        if (typeof h.forEach === 'function') {
          h.forEach(function(val, key) { recordHeader(key, val); });
        } else if (Array.isArray(h)) {
          for (var i = 0; i < h.length; i++) {
            if (Array.isArray(h[i]) && h[i].length >= 2) recordHeader(h[i][0], h[i][1]);
          }
        } else if (typeof h === 'object') {
          for (var key in h) recordHeader(key, h[key]);
        }
      } catch (_) {}
    }

    function decodeBodySync(body) {
      if (!body) return null;
      if (typeof body === 'string') return body;
      try {
        if (typeof TextDecoder !== 'undefined' && (body instanceof ArrayBuffer || ArrayBuffer.isView(body))) {
          return new TextDecoder('utf-8').decode(body);
        }
      } catch (_) {}
      return null;
    }

    function recordPathfinderRequest(urlStr, bodyText) {
      if (!urlStr || urlStr.indexOf('pathfinder/') === -1) return null;
      window.__owlPathfinderUrl = urlStr.split('?')[0];
      var op = null;
      try {
        if (bodyText && typeof bodyText === 'string') {
          var parsed = JSON.parse(bodyText);
          op = parsed && parsed.operationName;
          if (op && parsed.extensions && parsed.extensions.persistedQuery) {
            window.__owlExtensions[op] = parsed.extensions;
            if (parsed.extensions.persistedQuery.sha256Hash) {
              window.__owlHashes[op] = parsed.extensions.persistedQuery.sha256Hash;
            }
          }
        } else if (urlStr.indexOf('operationName=') !== -1) {
          var u = new URL(urlStr, location.origin);
          op = u.searchParams.get('operationName');
          var ext = u.searchParams.get('extensions');
          if (op && ext) {
            var pe = JSON.parse(ext);
            window.__owlExtensions[op] = pe;
            if (pe.persistedQuery && pe.persistedQuery.sha256Hash) {
              window.__owlHashes[op] = pe.persistedQuery.sha256Hash;
            }
          }
        }
      } catch (_) {}
      return op;
    }

    function storePathfinderResponse(op, j) {
      if (!j || !j.data) return;
      if (op) window.__owlResponses[op] = j;
      var d = j.data;
      if (d.me) {
        if (d.me.libraryV3) window.__owlResponses['libraryV3'] = j;
        if (d.me.profile) window.__owlResponses['profileAttributes'] = j;
        if (d.me.library && d.me.library.tracks) window.__owlResponses['fetchLibraryTracks'] = j;
      }
      if (d.playlistV2 && d.playlistV2.content) {
        window.__owlResponses['fetchPlaylist'] = j;
      }
    }

    var origFetch = window.fetch;
    if (origFetch) {
      window.fetch = function(input, init) {
        var urlStr = '';
        var op = null;
        var isPathfinder = false;
        try {
          urlStr = typeof input === 'string' ? input : (input && input.url ? String(input.url) : '');
          isPathfinder = urlStr.indexOf('pathfinder/') !== -1;
          if (input && input.headers) scanHeaders(input.headers);
          if (init && init.headers) scanHeaders(init.headers);
          var syncBody = decodeBodySync(init && init.body);
          op = recordPathfinderRequest(urlStr, syncBody);
          if (!op && isPathfinder && input && typeof input.clone === 'function') {
            input.clone().text().then(function(bt) {
              recordPathfinderRequest(urlStr, bt);
            }).catch(function() {});
          }
        } catch (_) {}

        var p = origFetch.apply(this, arguments);
        if (isPathfinder || op || urlStr.indexOf('/api/token') !== -1) {
          p.then(function(res) {
            try {
              res.clone().json().then(function(j) {
                if (urlStr.indexOf('/api/token') !== -1) {
                  if (j && typeof j.accessToken === 'string' && j.accessToken.length > 20) {
                    if (j.isAnonymous === false || !window.__owlBearer) {
                      window.__owlBearer = j.accessToken;
                    }
                    if (j.isAnonymous === false) {
                      window.__owlConfirmedNonAnon = true;
                    }
                  }
                } else {
                  storePathfinderResponse(op, j);
                }
              }).catch(function() {});
            } catch (_) {}
          }).catch(function() {});
        }
        return p;
      };
    }

    var origOpen = XMLHttpRequest.prototype.open;
    var origSetHeader = XMLHttpRequest.prototype.setRequestHeader;
    var origSend = XMLHttpRequest.prototype.send;

    XMLHttpRequest.prototype.open = function(method, url) {
      this.__owlUrl = String(url || '');
      return origOpen.apply(this, arguments);
    };
    XMLHttpRequest.prototype.setRequestHeader = function(name, value) {
      recordHeader(name, value);
      return origSetHeader.apply(this, arguments);
    };
    XMLHttpRequest.prototype.send = function(body) {
      var xhr = this;
      var urlStr = xhr.__owlUrl || '';
      var isPathfinder = urlStr.indexOf('pathfinder/') !== -1;
      var op = recordPathfinderRequest(urlStr, decodeBodySync(body));
      if (isPathfinder || op || urlStr.indexOf('/api/token') !== -1) {
        xhr.addEventListener('load', function() {
          try {
            var j = JSON.parse(xhr.responseText);
            if (urlStr.indexOf('/api/token') !== -1) {
              if (j && typeof j.accessToken === 'string' && j.accessToken.length > 20) {
                if (j.isAnonymous === false || !window.__owlBearer) {
                  window.__owlBearer = j.accessToken;
                }
                if (j.isAnonymous === false) {
                  window.__owlConfirmedNonAnon = true;
                }
              }
            } else {
              storePathfinderResponse(op, j);
            }
          } catch (_) {}
        });
      }
      return origSend.apply(this, arguments);
    };

    window.__owlQueryPathfinder = async function(operationName, variables) {
      var ext = window.__owlExtensions[operationName] || (
        window.__owlHashes[operationName]
          ? { persistedQuery: { version: 1, sha256Hash: window.__owlHashes[operationName] } }
          : null
      );
      if (!ext || !window.__owlBearer) return null;
      var headers = {
        'Authorization': 'Bearer ' + window.__owlBearer,
        'Content-Type': 'application/json',
        'Accept': 'application/json',
        'app-platform': 'WebPlayer'
      };
      if (window.__owlClientToken) headers['client-token'] = window.__owlClientToken;
      var r = await origFetch(window.__owlPathfinderUrl, {
        method: 'POST',
        headers: headers,
        body: JSON.stringify({
          variables: variables,
          operationName: operationName,
          extensions: ext
        })
      });
      if (!r.ok) return null;
      return await r.json();
    };
  })();
  """

  /// JS helper evaluated inside `open.spotify.com` ONLY AFTER `sp_dc` cookie is
  /// confirmed in `WKHTTPCookieStore`. Waits briefly for `libraryV3` / sidebar
  /// playlists to hydrate, then extracts profile + `likedCount` + `playlists`.
  static let spotifyExtractOverviewAsyncJS: String = """
  if (document.readyState === 'loading') {
    return null;
  }
  const hasLoginBtn = !!document.querySelector('[data-testid="login-button"], a[href*="accounts.spotify.com"][href*="login"]');
  if (hasLoginBtn) {
    return null;
  }

  // Ensure the Web Player app shell has mounted before closing the login window.
  const hasAppShell = !!(
    (window.__owlResponses && (window.__owlResponses['libraryV3'] || window.__owlResponses['profileAttributes'])) ||
    document.querySelector('[data-testid="user-widget-link"], [data-testid="now-playing-bar"], [data-testid="rootlist"], a[href="/collection/tracks"], #main nav')
  );
  if (!hasAppShell) {
    return null;
  }

  // Wait up to 2.0s (8 x 250ms) for libraryV3 response to arrive so playlist counts are exact.
  for (let i = 0; i < 8; i++) {
    if (window.__owlResponses && window.__owlResponses['libraryV3']) break;
    await new Promise(r => setTimeout(r, 250));
  }

  // Also check <script id="session"> if bearer wasn't captured yet.
  if (!window.__owlBearer) {
    try {
      const sEl = document.getElementById('session');
      if (sEl && sEl.textContent) {
        const sObj = JSON.parse(sEl.textContent);
        if (sObj && typeof sObj.accessToken === 'string') {
          window.__owlBearer = sObj.accessToken;
        }
      }
    } catch (_) {}
  }

  let userId = 'spotify_user';
  let displayName = 'Spotify';
  let avatarUrl = null;

  const pData = window.__owlResponses && window.__owlResponses['profileAttributes'];
  const prof = pData && pData.data && pData.data.me && pData.data.me.profile;
  if (prof) {
    const uri = String(prof.uri || '');
    userId = uri.indexOf('spotify:user:') === 0 ? uri.slice(13) : String(prof.username || 'spotify_user');
    displayName = String(prof.name || userId);
    const sources = prof.avatar && prof.avatar.sources;
    if (Array.isArray(sources) && sources.length > 0 && sources[0].url) {
      avatarUrl = String(sources[0].url);
    }
  } else {
    const uw = document.querySelector('[data-testid="user-widget-link"], button[aria-label][data-encore-id]');
    if (uw) {
      const label = uw.getAttribute('aria-label') || uw.getAttribute('title') || '';
      if (label && label.length < 60) displayName = label;
      const img = uw.querySelector('img');
      if (img && img.src) avatarUrl = img.src;
    }
  }

  let likedCount = 0;
  const playlists = [];
  const seenIds = {};

  function collectLibraryItems(items) {
    if (!Array.isArray(items)) return;
    for (const wrapper of items) {
      const item = (wrapper && wrapper.item) || wrapper;
      const data = (item && item.data) || item;
      if (!data) continue;
      const uri = String(data._uri || data.uri || item._uri || item.uri || '');
      const typename = String(data.__typename || '');
      if (uri === 'spotify:collection:tracks' || typename === 'PseudoPlaylist') {
        const c = Number(data.count ?? data.totalCount ?? item.count ?? 0);
        if (c > 0) likedCount = c;
        continue;
      }
      if (uri.indexOf('spotify:playlist:') === 0 || typename === 'Playlist') {
        const id = uri.indexOf('spotify:playlist:') === 0 ? uri.slice(17) : '';
        const name = String(data.name || '').trim();
        if (!id || !name || seenIds[id]) continue;
        seenIds[id] = true;
        let cover = null;
        const imgItems = data.images && data.images.items;
        if (Array.isArray(imgItems) && imgItems.length > 0) {
          const srcs = imgItems[0] && imgItems[0].sources;
          if (Array.isArray(srcs) && srcs.length > 0 && srcs[0].url) {
            cover = String(srcs[0].url);
          }
        }
        const count = Number(data.count ?? data.totalCount ?? item.count ?? 0);
        playlists.push({
          id: id,
          title: name,
          trackCount: isNaN(count) ? 0 : count,
          artworkUrl: cover
        });
      }
    }
  }

  let lv3 = window.__owlResponses && window.__owlResponses['libraryV3'];
  if (window.__owlQueryPathfinder && window.__owlHashes['libraryV3']) {
    try {
      const fullLib = await window.__owlQueryPathfinder('libraryV3', {
        filters: [],
        order: null,
        textFilter: '',
        features: ['LIKED_SONGS', 'YOUR_EPISODES_V2', 'PRERELEASES', 'EVENTS'],
        limit: 200,
        offset: 0,
        flatten: true,
        expandedFolders: [],
        folderUri: null,
        includeFoldersWhenFlattening: false
      });
      if (fullLib && fullLib.data) lv3 = fullLib;
    } catch (_) {}
  }

  if (lv3 && lv3.data && lv3.data.me && lv3.data.me.libraryV3) {
    collectLibraryItems(lv3.data.me.libraryV3.items);
  }

  // Fallback DOM scrape of left sidebar & page links (works even in collapsed icon rail via aria-label!).
  if (playlists.length === 0) {
    const els = document.querySelectorAll('a[href*="/playlist/"], [aria-labelledby*="listrow-title-spotify:playlist:"]');
    els.forEach(el => {
      let id = '';
      const href = el.getAttribute('href') || '';
      if (href.indexOf('/playlist/') !== -1) {
        id = href.split('/playlist/')[1].split('?')[0].split('/')[0].trim();
      } else {
        const labelled = el.getAttribute('aria-labelledby') || '';
        const m = labelled.match(/spotify:playlist:([A-Za-z0-9]+)/);
        if (m) id = m[1];
      }
      let title = (el.textContent || '').trim();
      if (!title) {
        title = (el.getAttribute('aria-label') || el.getAttribute('title') || '').trim();
      }
      if (!title && id) {
        const titleNode = document.getElementById('listrow-title-spotify:playlist:' + id);
        if (titleNode) title = (titleNode.textContent || '').trim();
      }
      let cover = null;
      const img = el.querySelector && el.querySelector('img');
      if (img && img.src) cover = img.src;
      if (id && title && !seenIds[id]) {
        seenIds[id] = true;
        playlists.push({ id: id, title: title, trackCount: 0, artworkUrl: cover });
      }
    });
  }

  return JSON.stringify({
    bearer: window.__owlBearer || '',
    clientToken: window.__owlClientToken || '',
    pathfinderUrl: window.__owlPathfinderUrl || '',
    hashes: window.__owlHashes || {},
    overview: {
      userId: userId,
      displayName: displayName,
      avatarUrl: avatarUrl,
      likedCount: likedCount,
      playlists: playlists
    }
  });
  """
}

// MARK: - Offscreen Spotify Harvester (Overview & Full Track Pagination)

private enum SpotifyHarvestMode {
  case overviewOnly
  case catalog(includeLikes: Bool, playlistIds: [String])
}

private final class OffscreenSpotifyHarvester: NSObject, WKNavigationDelegate {
  private let spDc: String
  private let mode: SpotifyHarvestMode
  private var completion: (([String: Any]?) -> Void)?
  private var webView: WKWebView?
  private var timeoutTimer: Timer?
  private var workerTask: Bool = false
  private var finished = false

  init(
    spDc: String,
    mode: SpotifyHarvestMode,
    completion: @escaping ([String: Any]?) -> Void
  ) {
    self.spDc = spDc
    self.mode = mode
    self.completion = completion
    super.init()
  }

  func start() {
    let store = WKWebsiteDataStore.nonPersistent()
    let contentController = WKUserContentController()
    contentController.addUserScript(
      WKUserScript(
        source: OwlSonicWebAuthChannel.spotifyInspectorScript,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: false
      )
    )

    let config = WKWebViewConfiguration()
    config.websiteDataStore = store
    config.userContentController = contentController

    let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800), configuration: config)
    wv.customUserAgent = OwlSonicWebAuthChannel.safariUserAgent
    wv.navigationDelegate = self
    self.webView = wv

    var props: [HTTPCookiePropertyKey: Any] = [
      .domain: ".spotify.com",
      .path: "/",
      .name: "sp_dc",
      .value: spDc,
      .secure: "TRUE",
    ]
    props[HTTPCookiePropertyKey("HttpOnly")] = "TRUE"

    guard let cookie = HTTPCookie(properties: props) else {
      finish(with: nil)
      return
    }

    let startUrlStr: String
    switch mode {
    case .overviewOnly:
      startUrlStr = "https://open.spotify.com/"
    case .catalog(let includeLikes, let playlistIds):
      if includeLikes {
        startUrlStr = "https://open.spotify.com/collection/tracks"
      } else if let firstPl = playlistIds.first {
        startUrlStr = "https://open.spotify.com/playlist/\(firstPl)"
      } else {
        finish(with: ["likedTracks": [], "playlistTracks": [:]])
        return
      }
    }

    store.httpCookieStore.setCookie(cookie) { [weak self] in
      guard let self = self, !self.finished, let url = URL(string: startUrlStr) else { return }
      wv.load(URLRequest(url: url))
    }

    timeoutTimer = Timer.scheduledTimer(withTimeInterval: 90.0, repeats: false) { [weak self] _ in
      self?.finish(with: nil)
    }
  }

  func cancel() {
    finish(with: nil)
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    guard !finished, !workerTask else { return }
    workerTask = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
      self?.runHarvestStep()
    }
  }

  private func runHarvestStep() {
    guard !finished, let wv = webView else { return }

    switch mode {
    case .overviewOnly:
      wv.callAsyncJavaScript(
        OwlSonicWebAuthChannel.spotifyExtractOverviewAsyncJS,
        arguments: [:],
        in: nil,
        in: .page
      ) { [weak self] res in
        guard let self = self, !self.finished else { return }
        if case .success(let val) = res,
           let jsonStr = val as? String,
           let data = jsonStr.data(using: .utf8),
           let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
          self.finish(with: parsed)
        } else {
          // Retry once more after 1.5s if Web Player bundle is still hydrating.
          DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self = self, !self.finished, let wv2 = self.webView else { return }
            wv2.callAsyncJavaScript(
              OwlSonicWebAuthChannel.spotifyExtractOverviewAsyncJS,
              arguments: [:],
              in: nil,
              in: .page
            ) { [weak self] res2 in
              guard let self = self, !self.finished else { return }
              if case .success(let val2) = res2,
                 let jsonStr2 = val2 as? String,
                 let data2 = jsonStr2.data(using: .utf8),
                 let parsed2 = (try? JSONSerialization.jsonObject(with: data2)) as? [String: Any] {
                self.finish(with: parsed2)
              } else {
                self.finish(with: nil)
              }
            }
          }
        }
      }

    case .catalog(let includeLikes, let playlistIds):
      harvestCatalog(wv: wv, includeLikes: includeLikes, playlistIds: playlistIds)
    }
  }

  private func harvestCatalog(wv: WKWebView, includeLikes: Bool, playlistIds: [String]) {
    let harvestScript = """
    function parseTrackNode(data, fallbackUri, addedAtIso) {
      if (!data) return null;
      const uri = String(data.uri || fallbackUri || '');
      const id = uri.indexOf('spotify:track:') === 0 ? uri.slice(14) : uri;
      const title = String(data.name || '').trim();
      if (!id || !title) return null;
      const artists = [];
      const aItems = (data.artists && data.artists.items) || [];
      for (const a of aItems) {
        const n = (a && a.profile && a.profile.name) || (a && a.name) || '';
        if (n) artists.push(String(n).trim());
      }
      let album = null;
      let artworkUrl = null;
      const alb = data.albumOfTrack || data.album;
      if (alb) {
        if (alb.name) album = String(alb.name).trim();
        const srcs = (alb.coverArt && alb.coverArt.sources) || alb.images || [];
        if (Array.isArray(srcs) && srcs.length > 0 && srcs[0].url) {
          artworkUrl = String(srcs[0].url);
        }
      }
      const durObj = data.trackDuration || data.duration;
      const durationMs = Number((durObj && durObj.totalMilliseconds) || data.duration_ms || 0);
      return {
        remoteId: id,
        title: title,
        artists: artists,
        album: album,
        durationMs: isNaN(durationMs) ? 0 : durationMs,
        artworkUrl: artworkUrl,
        addedAt: addedAtIso || null
      };
    }

    function scrapeDomTrackRows() {
      const rows = document.querySelectorAll('[data-testid="tracklist-row"]');
      const domTracks = [];
      let idx = 0;
      rows.forEach(row => {
        idx++;
        const titleLink = row.querySelector('a[href*="/track/"], [data-testid="internal-track-link"]');
        let id = '';
        let title = '';
        if (titleLink) {
          const href = titleLink.getAttribute('href') || '';
          if (href.indexOf('/track/') !== -1) {
            id = href.split('/track/')[1].split('?')[0].split('/')[0].trim();
          }
          title = (titleLink.textContent || '').trim();
        }
        if (!title) {
          const tNode = row.querySelector('div[dir="auto"]');
          if (tNode) title = (tNode.textContent || '').trim();
        }
        if (!title) return;
        if (!id) id = 'dom_' + idx + '_' + title.toLowerCase().replace(/[^a-z0-9]+/g, '_');
        const artists = [];
        row.querySelectorAll('a[href*="/artist/"]').forEach(a => {
          const an = (a.textContent || '').trim();
          if (an && artists.indexOf(an) === -1) artists.push(an);
        });
        let album = null;
        const albLink = row.querySelector('a[href*="/album/"]');
        if (albLink) {
          const aln = (albLink.textContent || '').trim();
          if (aln) album = aln;
        }
        let artworkUrl = null;
        const img = row.querySelector('img');
        if (img && img.src) artworkUrl = img.src;
        domTracks.push({
          remoteId: id,
          title: title,
          artists: artists,
          album: album,
          durationMs: 0,
          artworkUrl: artworkUrl,
          addedAt: null
        });
      });
      return domTracks;
    }

    // Wait up to 4s until Bearer token or fetchLibraryTracks response is ready.
    for (let w = 0; w < 16 && !window.__owlBearer && !(window.__owlResponses && window.__owlResponses['fetchLibraryTracks']); w++) {
      await new Promise(r => setTimeout(r, 250));
    }

    const likedTracks = [];
    if (includeLikes) {
      for (let w = 0; w < 12 && !window.__owlHashes['fetchLibraryTracks'] && !(window.__owlResponses && window.__owlResponses['fetchLibraryTracks']); w++) {
        await new Promise(r => setTimeout(r, 250));
      }
      if (window.__owlHashes['fetchLibraryTracks'] || (window.__owlResponses && window.__owlResponses['fetchLibraryTracks'])) {
        let offset = 0;
        const limit = 50;
        while (offset < 5000) {
          const page = (offset === 0 && window.__owlResponses && window.__owlResponses['fetchLibraryTracks'])
            ? window.__owlResponses['fetchLibraryTracks']
            : (window.__owlHashes['fetchLibraryTracks']
                ? await window.__owlQueryPathfinder('fetchLibraryTracks', { offset: offset, limit: limit })
                : null);
          const tracksObj = page && page.data && page.data.me && page.data.me.library && page.data.me.library.tracks;
          const items = tracksObj && tracksObj.items;
          if (!Array.isArray(items) || items.length === 0) break;
          for (const slot of items) {
            const addedIso = slot && slot.addedAt && slot.addedAt.isoString;
            const tw = slot && slot.track;
            const parsed = parseTrackNode(tw && tw.data, tw && tw._uri, addedIso);
            if (parsed) likedTracks.push(parsed);
          }
          const total = Number(tracksObj.totalCount || 0);
          offset += items.length;
          if (offset >= total || !window.__owlHashes['fetchLibraryTracks']) break;
        }
      }
      if (likedTracks.length === 0) {
        const domFallback = scrapeDomTrackRows();
        for (const dt of domFallback) likedTracks.push(dt);
      }
    }

    return JSON.stringify({
      likedTracks: likedTracks,
      hasPlaylistHash: !!(window.__owlHashes['fetchPlaylist'] || window.__owlHashes['fetchPlaylistContents'])
    });
    """

    wv.callAsyncJavaScript(
      harvestScript,
      arguments: ["includeLikes": includeLikes],
      in: nil,
      in: .page
    ) { [weak self] res in
      guard let self = self, !self.finished else { return }
      var likedTracks: [[String: Any]] = []
      if case .success(let val) = res,
         let str = val as? String,
         let data = str.data(using: .utf8),
         let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
         let lt = obj["likedTracks"] as? [[String: Any]] {
        likedTracks = lt
      }

      if playlistIds.isEmpty {
        self.finish(with: ["likedTracks": likedTracks, "playlistTracks": [:]])
        return
      }
      self.harvestPlaylistsSequentially(
        wv: wv,
        remainingIds: playlistIds,
        likedTracks: likedTracks,
        accumulated: [:]
      )
    }
  }

  private func harvestPlaylistsSequentially(
    wv: WKWebView,
    remainingIds: [String],
    likedTracks: [[String: Any]],
    accumulated: [String: [[String: Any]]]
  ) {
    guard !finished else { return }
    guard let nextId = remainingIds.first else {
      finish(with: ["likedTracks": likedTracks, "playlistTracks": accumulated])
      return
    }
    let rest = Array(remainingIds.dropFirst())

    // If fetchPlaylist hash is already known in this WebView, query directly via
    // JS without reloading the page; otherwise navigate once to /playlist/<id>
    // so Spotify's own bundle registers fetchPlaylist's exact current hash!
    let plScript = """
    function parsePlTrack(slot) {
      if (!slot) return null;
      const addedIso = slot.addedAt && slot.addedAt.isoString;
      const itemV2 = slot.itemV2 || slot.item;
      const data = itemV2 && itemV2.data;
      if (!data) return null;
      const uri = String(data.uri || '');
      const id = uri.indexOf('spotify:track:') === 0 ? uri.slice(14) : uri;
      const title = String(data.name || '').trim();
      if (!id || !title) return null;
      const artists = [];
      const aItems = (data.artists && data.artists.items) || [];
      for (const a of aItems) {
        const n = (a && a.profile && a.profile.name) || (a && a.name) || '';
        if (n) artists.push(String(n).trim());
      }
      let album = null;
      let artworkUrl = null;
      const alb = data.albumOfTrack || data.album;
      if (alb) {
        if (alb.name) album = String(alb.name).trim();
        const srcs = (alb.coverArt && alb.coverArt.sources) || alb.images || [];
        if (Array.isArray(srcs) && srcs.length > 0 && srcs[0].url) {
          artworkUrl = String(srcs[0].url);
        }
      }
      const durObj = data.trackDuration || data.duration;
      const durationMs = Number((durObj && durObj.totalMilliseconds) || 0);
      return {
        remoteId: id,
        title: title,
        artists: artists,
        album: album,
        durationMs: isNaN(durationMs) ? 0 : durationMs,
        artworkUrl: artworkUrl,
        addedAt: addedIso || null
      };
    }

    const opName = window.__owlHashes['fetchPlaylist']
      ? 'fetchPlaylist'
      : (window.__owlHashes['fetchPlaylistContents'] ? 'fetchPlaylistContents' : null);
    if (!opName && !alreadyNavigated) {
      return JSON.stringify({ needNavigate: true });
    }

    const out = [];
    if (opName) {
      let offset = 0;
      const limit = 100;
      while (offset < 5000) {
        const resp = await window.__owlQueryPathfinder(opName, {
          uri: 'spotify:playlist:' + playlistId,
          offset: offset,
          limit: limit,
          enableWatchFeedEntrypoint: false
        });
        const content = resp && resp.data && resp.data.playlistV2 && resp.data.playlistV2.content;
        const items = content && content.items;
        if (!Array.isArray(items) || items.length === 0) break;
        for (const slot of items) {
          const t = parsePlTrack(slot);
          if (t) out.push(t);
        }
        const total = Number(content.totalCount || 0);
        offset += items.length;
        if (offset >= total) break;
      }
    } else if (window.__owlResponses && window.__owlResponses['fetchPlaylist']) {
      const resp = window.__owlResponses['fetchPlaylist'];
      const content = resp && resp.data && resp.data.playlistV2 && resp.data.playlistV2.content;
      const items = (content && content.items) || [];
      for (const slot of items) {
        const t = parsePlTrack(slot);
        if (t) out.push(t);
      }
    }
    return JSON.stringify({ needNavigate: false, tracks: out });
    """

    wv.callAsyncJavaScript(
      plScript,
      arguments: ["playlistId": nextId, "alreadyNavigated": false],
      in: nil,
      in: .page
    ) { [weak self] res in
      guard let self = self, !self.finished else { return }
      if case .success(let val) = res,
         let str = val as? String,
         let data = str.data(using: .utf8),
         let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
        if (obj["needNavigate"] as? Bool) == true {
          if let plUrl = URL(string: "https://open.spotify.com/playlist/\(nextId)") {
            wv.load(URLRequest(url: plUrl))
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) { [weak self] in
              guard let self = self, !self.finished else { return }
              wv.callAsyncJavaScript(
                plScript,
                arguments: ["playlistId": nextId, "alreadyNavigated": true],
                in: nil,
                in: .page
              ) { [weak self] res2 in
                guard let self = self, !self.finished else { return }
                var nextAcc = accumulated
                if case .success(let val2) = res2,
                   let str2 = val2 as? String,
                   let data2 = str2.data(using: .utf8),
                   let obj2 = (try? JSONSerialization.jsonObject(with: data2)) as? [String: Any],
                   let tr = obj2["tracks"] as? [[String: Any]] {
                  nextAcc[nextId] = tr
                }
                self.harvestPlaylistsSequentially(
                  wv: wv,
                  remainingIds: rest,
                  likedTracks: likedTracks,
                  accumulated: nextAcc
                )
              }
            }
            return
          }
        } else if let tr = obj["tracks"] as? [[String: Any]] {
          var nextAcc = accumulated
          nextAcc[nextId] = tr
          self.harvestPlaylistsSequentially(
            wv: wv,
            remainingIds: rest,
            likedTracks: likedTracks,
            accumulated: nextAcc
          )
          return
        }
      }
      self.harvestPlaylistsSequentially(
        wv: wv,
        remainingIds: rest,
        likedTracks: likedTracks,
        accumulated: accumulated
      )
    }
  }

  private func finish(with payload: [String: Any]?) {
    guard !finished else { return }
    finished = true
    timeoutTimer?.invalidate()
    timeoutTimer = nil
    webView?.stopLoading()
    webView = nil
    let cb = completion
    completion = nil
    cb?(payload)
  }
}

// MARK: - Interactive Login Window

private final class NativeWebAuthSession: NSObject,
  NSWindowDelegate,
  WKNavigationDelegate,
  WKUIDelegate,
  WKHTTPCookieStoreObserver
{
  private let provider: String
  private let initialURL: URL
  private let windowTitle: String
  private weak var parentWindow: NSWindow?
  private var completion: (([String: Any]?) -> Void)?

  private var authWindow: NSWindow?
  private var popupWindows: [WKWebView: NSWindow] = [:]
  private var webView: WKWebView?
  private var progressIndicator: NSProgressIndicator?
  private var dataStore: WKWebsiteDataStore?
  private var pollTimer: Timer?
  private var finished = false
  private var probingSpotify = false

  init(
    provider: String,
    initialURL: URL,
    windowTitle: String,
    parentWindow: NSWindow?,
    completion: @escaping ([String: Any]?) -> Void
  ) {
    self.provider = provider
    self.initialURL = initialURL
    self.windowTitle = windowTitle
    self.parentWindow = parentWindow
    self.completion = completion
    super.init()
  }

  func present() {
    let store = WKWebsiteDataStore.nonPersistent()
    self.dataStore = store
    store.httpCookieStore.add(self)

    let contentController = WKUserContentController()
    if provider == "spotify" {
      contentController.addUserScript(
        WKUserScript(
          source: OwlSonicWebAuthChannel.spotifyInspectorScript,
          injectionTime: .atDocumentStart,
          forMainFrameOnly: false
        )
      )
    }

    let config = WKWebViewConfiguration()
    config.websiteDataStore = store
    config.userContentController = contentController
    config.preferences.javaScriptCanOpenWindowsAutomatically = true

    let rect = NSRect(x: 0, y: 0, width: 860, height: 700)
    let win = NSWindow(
      contentRect: rect,
      styleMask: [.titled, .closable, .resizable, .miniaturizable],
      backing: .buffered,
      defer: false
    )
    win.title = windowTitle
    win.appearance = NSAppearance(named: .darkAqua)
    win.backgroundColor = NSColor(calibratedWhite: 0.07, alpha: 1.0)
    win.isReleasedWhenClosed = false
    win.delegate = self
    if let parent = parentWindow {
      let pf = parent.frame
      win.setFrameOrigin(
        NSPoint(x: pf.midX - rect.width / 2, y: pf.midY - rect.height / 2)
      )
    } else {
      win.center()
    }

    let container = NSView(frame: rect)
    container.autoresizingMask = [.width, .height]

    let bar = NSProgressIndicator(frame: NSRect(x: 0, y: rect.height - 3, width: rect.width, height: 3))
    bar.style = .bar
    bar.isIndeterminate = true
    bar.autoresizingMask = [.width, .minYMargin]
    bar.startAnimation(nil)

    let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: rect.width, height: rect.height - 3), configuration: config)
    wv.autoresizingMask = [.width, .height]
    wv.customUserAgent = OwlSonicWebAuthChannel.safariUserAgent
    wv.navigationDelegate = self
    wv.uiDelegate = self

    container.addSubview(wv)
    container.addSubview(bar)
    win.contentView = container

    self.authWindow = win
    self.webView = wv
    self.progressIndicator = bar

    NSApp.activate(ignoringOtherApps: true)
    win.makeKeyAndOrderFront(nil)
    win.makeFirstResponder(wv)

    wv.load(URLRequest(url: initialURL))

    pollTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
      self?.pollAuthState()
    }
  }

  func cancelAndClose() {
    finish(with: nil)
  }

  private func finish(with payload: [String: Any]?) {
    guard !finished else { return }
    finished = true

    pollTimer?.invalidate()
    pollTimer = nil

    if let store = dataStore {
      store.httpCookieStore.remove(self)
    }

    for (_, popupWin) in popupWindows {
      popupWin.delegate = nil
      popupWin.close()
    }
    popupWindows.removeAll()

    if let win = authWindow {
      win.delegate = nil
      win.close()
    }
    authWindow = nil
    webView = nil
    dataStore = nil

    let cb = completion
    completion = nil
    cb?(payload)
  }

  func windowWillClose(_ notification: Notification) {
    guard let closing = notification.object as? NSWindow else { return }
    if closing === authWindow {
      finish(with: nil)
    } else if let match = popupWindows.first(where: { $0.value === closing }) {
      popupWindows.removeValue(forKey: match.key)
    }
  }

  func webView(
    _ webView: WKWebView,
    createWebViewWith configuration: WKWebViewConfiguration,
    for navigationAction: WKNavigationAction,
    windowFeatures: WKWindowFeatures
  ) -> WKWebView? {
    let popupRect = NSRect(x: 0, y: 0, width: 480, height: 620)
    let popupWin = NSWindow(
      contentRect: popupRect,
      styleMask: [.titled, .closable, .resizable],
      backing: .buffered,
      defer: false
    )
    popupWin.title = windowTitle
    popupWin.appearance = NSAppearance(named: .darkAqua)
    popupWin.isReleasedWhenClosed = false
    popupWin.delegate = self
    if let mainWin = authWindow {
      let mf = mainWin.frame
      popupWin.setFrameOrigin(NSPoint(x: mf.minX + 20, y: mf.minY + 20))
    } else {
      popupWin.center()
    }

    let popupWV = WKWebView(frame: popupRect, configuration: configuration)
    popupWV.autoresizingMask = [.width, .height]
    popupWV.customUserAgent = OwlSonicWebAuthChannel.safariUserAgent
    popupWV.navigationDelegate = self
    popupWV.uiDelegate = self
    popupWin.contentView = popupWV
    popupWindows[popupWV] = popupWin

    popupWin.makeKeyAndOrderFront(nil)
    popupWin.makeFirstResponder(popupWV)
    return popupWV
  }

  func webViewDidClose(_ webView: WKWebView) {
    if let popupWin = popupWindows.removeValue(forKey: webView) {
      popupWin.delegate = nil
      popupWin.close()
    }
  }

  func webView(
    _ webView: WKWebView,
    decidePolicyFor navigationAction: WKNavigationAction,
    decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
  ) {
    if let urlStr = navigationAction.request.url?.absoluteString,
       inspectURL(urlStr) {
      decisionHandler(.cancel)
      return
    }
    decisionHandler(.allow)
  }

  func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
    progressIndicator?.isHidden = false
    progressIndicator?.startAnimation(nil)
    if let urlStr = webView.url?.absoluteString {
      _ = inspectURL(urlStr)
    }
  }

  func webView(
    _ webView: WKWebView,
    didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!
  ) {
    if let urlStr = webView.url?.absoluteString {
      _ = inspectURL(urlStr)
    }
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    progressIndicator?.stopAnimation(nil)
    progressIndicator?.isHidden = true
    if let urlStr = webView.url?.absoluteString, inspectURL(urlStr) {
      return
    }
    pollAuthState()
  }

  private func inspectURL(_ urlStr: String) -> Bool {
    guard !finished else { return true }
    if provider == "yandex_music", let token = Self.extractYandexToken(from: urlStr) {
      finish(with: ["secret": token])
      return true
    }
    return false
  }

  private static func extractYandexToken(from urlStr: String) -> String? {
    guard let comps = URLComponents(string: urlStr) else { return nil }
    if let frag = comps.fragment, frag.contains("access_token=") {
      var fragComps = URLComponents()
      fragComps.query = frag
      if let tok = fragComps.queryItems?.first(where: { $0.name == "access_token" })?.value,
         !tok.isEmpty {
        return tok
      }
    }
    if let tok = comps.queryItems?.first(where: { $0.name == "access_token" })?.value,
       !tok.isEmpty {
      return tok
    }
    return nil
  }

  func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
    pollAuthState()
  }

  private func pollAuthState() {
    guard !finished, let store = dataStore else { return }

    if provider == "yandex_music", let urlStr = webView?.url?.absoluteString {
      _ = inspectURL(urlStr)
      return
    }

    store.httpCookieStore.getAllCookies { [weak self] cookies in
      guard let self = self, !self.finished else { return }

      if self.provider == "soundcloud" {
        if let oauth = cookies.first(where: {
          $0.name == "oauth_token" && $0.domain.contains("soundcloud") && !$0.value.isEmpty
        }) {
          let value = oauth.value.removingPercentEncoding ?? oauth.value
          self.finish(with: ["secret": value])
          return
        }
      } else if self.provider == "spotify" {
        guard !self.probingSpotify else { return }
        if let spDc = cookies.first(where: {
          $0.name == "sp_dc" && $0.domain.contains("spotify") && !$0.value.isEmpty
        })?.value {
          let host = self.webView?.url?.host ?? ""
          if host.contains("open.spotify.com") {
            self.probingSpotify = true
            self.extractAuthenticatedSpotifySession(spDc: spDc)
          }
        }
      }
    }
  }

  private func extractAuthenticatedSpotifySession(spDc: String) {
    guard !finished, let wv = webView else {
      probingSpotify = false
      return
    }

    wv.callAsyncJavaScript(
      OwlSonicWebAuthChannel.spotifyExtractOverviewAsyncJS,
      arguments: [:],
      in: nil,
      in: .page
    ) { [weak self] result in
      guard let self = self, !self.finished else { return }
      self.probingSpotify = false

      guard case .success(let value) = result,
            let jsonStr = value as? String,
            let data = jsonStr.data(using: .utf8),
            let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
        return
      }

      let bearer = (parsed["bearer"] as? String) ?? ""
      var meta: [String: Any] = ["spDc": spDc]
      if !bearer.isEmpty { meta["bearer"] = bearer }
      if let ct = parsed["clientToken"] as? String, !ct.isEmpty { meta["clientToken"] = ct }
      if let pfUrl = parsed["pathfinderUrl"] as? String, !pfUrl.isEmpty { meta["pathfinderUrl"] = pfUrl }
      if let hashes = parsed["hashes"] as? [String: Any], !hashes.isEmpty { meta["hashes"] = hashes }
      if let overview = parsed["overview"] as? [String: Any] { meta["overview"] = overview }

      let secondaryStr: String
      if let metaData = try? JSONSerialization.data(withJSONObject: meta),
         let encoded = String(data: metaData, encoding: .utf8) {
        secondaryStr = encoded
      } else {
        secondaryStr = spDc
      }

      self.finish(with: [
        "secret": bearer.isEmpty ? spDc : bearer,
        "secondarySecret": secondaryStr,
      ])
    }
  }
}

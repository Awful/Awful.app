//  RenderView.js
//
//  Copyright 2017 Awful Contributors. CC BY-NC-SA 3.0 US https://github.com/Awful/Awful.app

// This file is loaded as a user script "at document end" into the `WKWebView` that renders announcements, posts, profiles, and private messages.

"use strict";

if (!window.Awful) {
    window.Awful = {};
}

// MARK: - Configuration Constants

/// How far ahead (in pixels) to start loading lazy content before it enters viewport
const LAZY_LOAD_LOOKAHEAD_DISTANCE = '600px';

/// CSS selectors used throughout the code
const SELECTORS = {
    LOADING_IMAGES: 'section.postbody img[src]:not(.awful-smile):not(.awful-avatar):not([loading="lazy"])',
    POST_ELEMENTS: 'post',
    LOTTIE_PLAYERS: 'lottie-player',
    /// [quote] bodies. Not [code] blocks, and not tweet or Bluesky embeds (which are also blockquotes).
    QUOTES: '.bbc-block:not(.code) > blockquote',
    /// Anything in a quote that makes it collapsible however short it is: images (but not smilies), videos, and embedded tweets and Bluesky posts.
    QUOTE_EMBEDS: 'img:not(.awful-smile), video, iframe, .tweet, .bluesky-post'
};

/// Timeout configuration for image loading
const IMAGE_LOAD_TIMEOUT_CONFIG = {
    /// Number of checks (maxImageChecks × connectionTimeout = the window) before a
    /// still-downloading image stops holding up the loading view's progress
    maxImageChecks: 3,

    /// Milliseconds to wait before resetting retry button text after failed retry
    retryResetDelay: 3000,

    /// Milliseconds between timeout checks for image loading
    connectionTimeout: 1000
};

/// Timeout for tweet embedding via Twitter API
/// 5 seconds gives enough time for API response while preventing indefinite waiting
const TWEET_EMBED_TIMEOUT = 5000;

/// Threshold for IntersectionObserver - triggers when even tiny fraction is visible
/// This minimal threshold ensures the observer fires as soon as element enters viewport
const INTERSECTION_THRESHOLD_MIN = 0.000001;

/// A quote longer than this many lines (or with an embed) can be collapsed to show at most this many lines (see `Awful.updateQuoteCollapsedLines`).
const QUOTE_COLLAPSED_LINES = 3;

/// How long a quote takes to collapse or expand when the user taps it. Its arrow's rotation in `_base.less` matches.
const QUOTE_COLLAPSE_DURATION_MS = 150;

// Holding a jumped-to post in place while content above it finishes loading; see `Awful.jumpToPostWithID` and `Awful.keepViewportSteady`.
/// How long (ms) after a jump the jumped-to post is held in place against content loading above it. Long enough for slow images on a slow connection; short enough that a scroll the app makes later (scroll to end, say) isn't undone by a straggler.
const SETTLING_JUMP_WINDOW = 10000;

/// How long (ms) after one of our scrolls a scroll event can still be its echo. WKWebView agrees the scroll position between two processes, and a stale position has been seen coming back some 50 ms after a programmatic scroll; that must not count as the reader scrolling.
const FOREIGN_SCROLL_GRACE = 300;

/// How many frames after a correction the settling post's position is checked and put right again if a stale scroll position came back.
const SETTLING_VERIFY_FRAMES = 20;

// MARK: - Utility Functions

/**
 * Sets up a Lottie player to load ghost animation data.
 * Helper to avoid code duplication for dead tweet/image badge initialization.
 * Properly removes existing listeners before adding new ones to prevent accumulation.
 *
 * @param {HTMLElement} container - The container element containing lottie-player elements
 */
Awful.setupGhostLottiePlayer = function(container) {
    const players = container.querySelectorAll(SELECTORS.LOTTIE_PLAYERS);
    players.forEach((lottiePlayer) => {
        if (lottiePlayer._ghostLoadHandler) {
            lottiePlayer.removeEventListener("rendered", lottiePlayer._ghostLoadHandler);
        }

        lottiePlayer._ghostLoadHandler = () => {
            const ghostData = document.getElementById("ghost-json-data");
            if (ghostData) {
                lottiePlayer.load(ghostData.innerText);
            }
        };

        lottiePlayer.addEventListener("rendered", lottiePlayer._ghostLoadHandler);
    });
};

/**
 * Sanitizes a URL to prevent XSS attacks.
 * Ensures URLs don't contain dangerous protocols like javascript: or data:text/html
 *
 * @param {string} url - The URL to sanitize
 * @returns {string} The sanitized URL or '#' if dangerous
 */
Awful.sanitizeURL = function(url) {
    if (!url) return '#';

    const urlLower = url.trim().toLowerCase();

    // Block dangerous protocols
    if (urlLower.startsWith('javascript:') ||
        urlLower.startsWith('vbscript:')) {
        return '#';
    }

    // Block all data: URLs except safe image formats
    if (urlLower.startsWith('data:') &&
        !urlLower.startsWith('data:image/')) {
        return '#';
    }

    return url;
};

/**
 * HTML-escapes a string to prevent XSS when used in HTML context.
 *
 * @param {string} str - The string to escape
 * @returns {string} The escaped string
 */
Awful.escapeHTML = function(str) {
    const div = document.createElement('div');
    div.textContent = str;
    return div.innerHTML;
};

/**
 * Replaces a failed image with a dead image badge. A failed image must never
 * render as nothing: the ghost setting only controls the Lottie animation, not
 * whether the badge (title, filename, retry link) appears. Reads
 * `Awful.renderGhostTweets` at failure time so early-attached listeners honor
 * the real setting.
 *
 * @param {HTMLImageElement} img - The image element that failed
 * @param {string} url - The URL that failed to load
 * @param {string} imageID - Unique ID for this image
 */
Awful.replaceWithDeadImageBadge = function(img, url, imageID) {
    if (!img.parentNode) { return; }

    const enableGhost = Awful.renderGhostTweets == true;
    const div = document.createElement('div');
    div.classList.add('dead-embed-container');
    if (!enableGhost) {
        div.classList.add('no-ghost');
    }
    div.innerHTML = Awful.deadImageBadgeHTML(url, imageID, enableGhost);
    img.parentNode.replaceChild(div, img);

    if (enableGhost) {
        Awful.setupGhostLottiePlayer(div);
    }
};

/**
 * Logs a failed image load and replaces the image with a dead image badge.
 * Lazy images don't count toward the loading view's progress tracker.
 *
 * @param {HTMLImageElement} img - The image element that failed
 * @param {string} imageID - Unique ID for this image
 */
Awful.handleImageLoadError = function(img, imageID) {
    console.error(`Image load failed: ${img.src}`);
    Awful.replaceWithDeadImageBadge(img, img.src, imageID);
};

/**
 * Watches one lazy image (`loading="lazy"`) for failure. Only an error listener
 * is attached, so native lazy loading is left alone — but an image that already
 * failed before we got here won't fire error again, so that's checked directly.
 *
 * @param {HTMLImageElement} img - The lazy image to watch
 * @param {string} imageID - Unique ID for this image
 */
Awful.watchLazyImage = function(img, imageID) {
    if (img.complete && img.naturalHeight === 0) {
        Awful.handleImageLoadError(img, imageID);
        return;
    }

    img.addEventListener('error', function() {
        Awful.handleImageLoadError(img, imageID);
    }, { once: true });
};

/**
 Retrieves an OEmbed HTML fragment.
 
 @param url The OEmbed URL.
 @returns The OEmbed response, probably JSON of some kind.
 @throws When the OEmbed response is unavailable.
 */
Awful.fetchOEmbed = async function(url) {
  return new Promise((resolve, reject) => {
    const chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';
    const id = [...new Array(8)].map(_ => chars.charAt(Math.floor(Math.random() * chars.length))).join('');
    waitingOEmbedResponses[id] = function(response) {
      delete waitingOEmbedResponses[id];
      if (response.error) {
        reject(response.error);
      } else {
        resolve(response.body);
      }
    };
    window.webkit.messageHandlers.fetchOEmbedFragment.postMessage({ id, url });
  });
};

// MARK: - Tweet Embedding Helper Functions

/**
 * Shows a dead tweet badge for a failed tweet.
 * Centralizes the logic for displaying dead tweet badges to avoid code duplication
 * between main embedding and retry functionality.
 *
 * @param {string} tweetID - The tweet ID
 * @param {string} tweetURL - The original tweet URL
 * @param {Element} containerToReplace - The element to replace with dead badge
 */
Awful.showDeadTweetBadge = function(tweetID, tweetURL, containerToReplace) {
    if (!window.Awful.renderGhostTweets || !containerToReplace || !containerToReplace.parentNode) {
        return;
    }

    const div = document.createElement('div');
    div.classList.add('dead-tweet-container');
    div.innerHTML = Awful.deadTweetBadgeHTML(tweetURL, tweetID);
    containerToReplace.parentNode.replaceChild(div, containerToReplace);
    Awful.setupGhostLottiePlayer(div);
};

/**
 * Calls Twitter widgets.load() with proper race condition handling.
 * Checks if widgets.js is fully loaded (has widgets property), otherwise queues the call
 * via twttr.ready() to ensure it executes after widgets.js finishes loading.
 */
Awful.loadTwitterWidgetsForEmbeds = function() {
    if (!window.twttr) {
        return;
    }

    if (window.twttr.widgets) {
        // Real widgets.js is loaded (has widgets property), call immediately
        twttr.widgets.load();
    } else {
        // widgets.js still loading (only has stub), queue the call
        twttr.ready(function() {
            twttr.widgets.load();
        });
    }
};

/**
 * Fetches a single tweet via JSONP with timeout protection and comprehensive error handling.
 * Centralizes all tweet fetching logic to ensure consistent behavior between main embedding
 * and retry functionality.
 *
 * @param {string} tweetID - The tweet ID to fetch
 * @param {Function} onSuccess - Called with (data, tweetID) on successful fetch
 * @param {Function} onFailure - Called with (reason, tweetID, data) on failure
 *                                 reason can be: 'timeout', 'api_error', 'network'
 * @returns {object} - Object with cleanup() function to manually abort the request
 */
Awful.fetchTweetOEmbed = function(tweetID, onSuccess, onFailure) {
    // Create unique callback name to prevent collisions when same tweet appears in multiple posts
    let callback = `jsonp_callback_${tweetID}`;
    let counter = 0;
    while (window[callback]) {
        callback = `jsonp_callback_${tweetID}_${++counter}`;
    }

    const script = document.createElement('script');
    const tweetTheme = Awful.tweetTheme();
    const validThemes = ['light', 'dark'];
    const safeTheme = validThemes.includes(tweetTheme) ? tweetTheme : 'light';
    script.src = `https://api.twitter.com/1/statuses/oembed.json?id=${tweetID}&omit_script=true&dnt=true&theme=${safeTheme}&callback=${callback}`;

    let timedOut = false;

    let timeoutId = setTimeout(function() {
        timedOut = true;
        cleanUp(script);
        console.error(`Tweet ${tweetID} embedding timed out after ${TWEET_EMBED_TIMEOUT}ms`);
        if (onFailure) {
            onFailure('timeout', tweetID);
        }
    }, TWEET_EMBED_TIMEOUT);

    // Track timeout for global cleanup on page unload
    if (!Awful.tweetEmbedTimeouts) {
        Awful.tweetEmbedTimeouts = [];
    }
    Awful.tweetEmbedTimeouts.push(timeoutId);

    window[callback] = function(data) {
        if (timedOut) {
            console.warn(`Ignoring late response for tweet ${tweetID}`);
            return;
        }

        clearTimeout(timeoutId);
        cleanUp(script);

        // Validate response - check for data existence but don't inspect HTML content (iframe issues)
        if (!data || !data.html || data.error) {
            console.error(`Tweet ${tweetID} API returned error:`, data ? data.error : 'No data');
            if (onFailure) {
                onFailure('api_error', tweetID, data);
            }
            return;
        }

        // Success
        if (onSuccess) {
            onSuccess(data, tweetID);
        }
    };

    script.onerror = function() {
        if (timedOut) return;
        cleanUp(this);
        console.error(`Tweet ${tweetID} network error`);
        if (onFailure) {
            onFailure('network', tweetID);
        }
    };

    function cleanUp(script) {
        clearTimeout(timeoutId);
        delete window[callback];
        if (script.parentNode) {
            script.parentNode.removeChild(script);
        }
    }

    document.body.appendChild(script);

    return { cleanup: function() { cleanUp(script); } };
};

/**
 * Embeds tweets within a specific post element using Twitter's OEmbed API.
 * Called by IntersectionObserver when a post enters the viewport.
 *
 * @param {Element} thisPostElement - The post element to process for tweet embeds
 */
Awful.embedTweetNow = function(thisPostElement) {
    // Check if already processing or processed
    if (thisPostElement.classList.contains("embed-processed") ||
        thisPostElement.classList.contains("embed-processing")) {
        return;
    }

    // Mark as processing to prevent duplicate IntersectionObserver calls during embedding
    thisPostElement.classList.add("embed-processing");

    const enableGhost = (window.Awful.renderGhostTweets == true);
    const tweetLinks = thisPostElement.querySelectorAll('a[data-tweet-id]');

    if (tweetLinks.length == 0) {
        // No tweets to embed, mark as processed immediately
        thisPostElement.classList.remove("embed-processing");
        thisPostElement.classList.add("embed-processed");
        return;
    }

    // Group tweet links by ID for deduplication
    const tweetIDsToLinks = {};
    Array.prototype.forEach.call(tweetLinks, function(a) {
        // Skip tweets with NWS content (use optional chaining to avoid null reference errors)
        if (a.parentElement?.querySelector('img.awful-smile[title=":nws:"]')) {
            return;
        }
        const tweetID = a.dataset.tweetId;
        if (!(tweetID in tweetIDsToLinks)) {
            tweetIDsToLinks[tweetID] = [];
        }
        tweetIDsToLinks[tweetID].push(a);
    });

    // Track completion of tweets in this post - only mark as processed when ALL complete
    let pendingTweets = Object.keys(tweetIDsToLinks).length;

    function markTweetComplete() {
        pendingTweets--;
        if (pendingTweets === 0) {
            // All tweets done (success or failure) - now safe to mark as processed
            thisPostElement.classList.remove("embed-processing");
            thisPostElement.classList.add("embed-processed");
        }
    }

    // Fetch and embed each unique tweet using shared helper function
    Object.keys(tweetIDsToLinks).forEach(function(tweetID) {
        const tweetLinks = tweetIDsToLinks[tweetID];

        // Get first link's URL for error messages
        const firstLink = tweetLinks[0];
        const tweetURL = firstLink ? firstLink.href : '';

        Awful.fetchTweetOEmbed(
            tweetID,
            // onSuccess callback
            function(data, tweetID) {
                // Replace all links for this tweet with embedded HTML
                tweetIDsToLinks[tweetID].forEach(function(a) {
                    if (a.parentNode) {
                        const div = document.createElement('div');
                        div.classList.add('tweet');
                        div.innerHTML = data.html;
                        a.parentNode.replaceChild(div, a);
                        Awful.checkQuotesContaining(div);
                    }
                });

                // Load Twitter widgets (with race condition fix)
                Awful.loadTwitterWidgetsForEmbeds();

                // Mark this tweet as complete
                markTweetComplete();
            },
            // onFailure callback
            function(reason, tweetID) {
                // Show dead tweet badge for all links with this tweet ID
                tweetIDsToLinks[tweetID].forEach(function(a) {
                    if (a.parentNode) {
                        Awful.showDeadTweetBadge(tweetID, tweetURL, a);
                    }
                });

                // Mark this tweet as complete (even though it failed)
                markTweetComplete();
            }
        );
    });
};

/**
 Callback for fetchOEmbed.
 
 @param id The value for the `id` key in the message body.
 @param response An object with either a `body` key with the JSON response, or an `error` key explaining a failure.
 */
Awful.didFetchOEmbed = function(id, response) {
  waitingOEmbedResponses[id]?.(response);
};
var waitingOEmbedResponses = {};


/**
 Loads Bluesky's embed.js once per document.

 Every oEmbed response carries its own `<script src=".../embed.js">`, but embed.js declares top-level `const`s, so running it a second time in the same document throws before it can scan. Loading it once and calling `window.bluesky.scan()` ourselves upgrades embeds that arrive after the first one.

 @returns A promise that resolves once `window.bluesky.scan` is available.
 */
Awful.loadBlueskyEmbedScript = function() {
  if (window.bluesky?.scan) {
    return Promise.resolve();
  }
  if (!Awful.blueskyEmbedScriptPromise) {
    Awful.blueskyEmbedScriptPromise = new Promise((resolve, reject) => {
      const script = document.createElement('script');
      script.async = true;
      script.charset = 'utf-8';
      script.src = 'https://embed.bsky.app/static/embed.js';
      script.addEventListener('load', () => resolve());
      script.addEventListener('error', () => {
        // Allow a later call to try again.
        Awful.blueskyEmbedScriptPromise = null;
        script.remove();
        reject(new Error('could not load Bluesky embed.js'));
      });
      document.head.appendChild(script);
    });
  }
  return Awful.blueskyEmbedScriptPromise;
};

/**
 Turns apparent links to Bluesky posts into actual embedded Bluesky posts as the posts containing them near the viewport (with the same lookahead as tweets), so offscreen embeds don't fetch and load their iframes up front.

 Safe to call again, e.g. after appending posts or toggling the setting: it only starts watching links it isn't already embedding.
 */
Awful.embedBlueskyPosts = function() {
  if (!Awful.blueskyLazyLoadObserver) {
    Awful.blueskyLazyLoadObserver = new IntersectionObserver(function(entries) {
      entries.forEach(function(entry) {
        if (entry.isIntersecting) {
          Awful.blueskyLazyLoadObserver.unobserve(entry.target);
          Awful.embedBlueskyPostsNow(entry.target);
        }
      });
    }, {
      root: null,
      rootMargin: `${LAZY_LOAD_LOOKAHEAD_DISTANCE} 0px`,
      threshold: INTERSECTION_THRESHOLD_MIN,
    });
  }

  for (const a of document.querySelectorAll('a[data-bluesky-post]:not([data-bluesky-pending])')) {
    // Watch the post rather than the link: a post skipped by `content-visibility` still has a box to intersect, while links inside it don't. Observing an element twice is harmless.
    Awful.blueskyLazyLoadObserver.observe(a.closest(SELECTORS.POST_ELEMENTS) || a);
  }
};

/**
 Embeds the Bluesky posts linked from within `container`.
 */
Awful.embedBlueskyPostsNow = function(container) {
  const links = container.matches('a[data-bluesky-post]') ? [container] : container.querySelectorAll('a[data-bluesky-post]');
  for (const a of links) {
    // Don't refetch links that are still in flight.
    if (a.dataset.blueskyPending !== undefined) {
      continue;
    }
    a.dataset.blueskyPending = '';

    (async function() {
      const search = new URLSearchParams();
      search.set('url', a.href);
      const url = `https://embed.bsky.app/oembed?${search}`;
      try {
        const oembed = await Awful.fetchOEmbed(url);
        if (!oembed.html || !a.isConnected) {
          delete a.dataset.blueskyPending;
          return;
        }
        const div = document.createElement('div');
        div.classList.add('bluesky-post');
        div.innerHTML = oembed.html;
        // We load embed.js ourselves, exactly once; see loadBlueskyEmbedScript.
        for (const scriptNode of div.querySelectorAll('script')) {
          scriptNode.remove();
        }
        // embed.js passes this attribute along to the embed iframe as `?colorMode=`. Set it before inserting, as embed.js scans the whole document when it first loads.
        for (const blockquote of div.querySelectorAll('blockquote[data-bluesky-uri]')) {
          blockquote.dataset.blueskyEmbedColorMode = Awful.blueskyColorMode();
        }
        a.parentNode.replaceChild(div, a);
        Awful.checkQuotesContaining(div);
        await Awful.loadBlueskyEmbedScript();
        window.bluesky.scan(div);
      } catch (error) {
        delete a.dataset.blueskyPending;
        console.error(`Could not embed Bluesky post from ${url}: ${error}`);
      }
    })();
  }
};

/**
 * Initializes lazy-loading tweet embeds using IntersectionObserver.
 * Tweets are embedded as posts enter the viewport (with a 600px lookahead).
 * Also sets up Lottie animation play/pause for ghost tweets in the viewport.
 */
Awful.embedTweets = function() {
  // Prevent concurrent setup to avoid race conditions where multiple calls could
  // create duplicate observers and listeners. The flag is reset in the finally block
  // to ensure it's always cleared even if errors occur.
  if (Awful.embedTweetsInProgress) {
    return;
  }
  Awful.embedTweetsInProgress = true;

  try {
    // Clean up any existing observers/timers before setting up new ones
    // This handles the case where embedTweets() is called multiple times on the same page
    Awful.cleanupObservers();

    Awful.loadTwitterWidgets();
    const enableGhost = (window.Awful.renderGhostTweets == true);

  // Set up IntersectionObserver for ghost Lottie animations (play/pause on scroll)
  if (enableGhost) {
    // Disconnect previous observer if it exists (prevents memory leak on re-render)
    if (Awful.ghostLottieObserver) {
      Awful.ghostLottieObserver.disconnect();
    }

    const ghostConfig = {
      root: document.body.posts,
      rootMargin: '0px',
      threshold: INTERSECTION_THRESHOLD_MIN,
    };

    Awful.ghostLottieObserver = new IntersectionObserver(function(posts) {
      posts.forEach((post) => {
        const players = post.target.querySelectorAll(SELECTORS.LOTTIE_PLAYERS);
        players.forEach((lottiePlayer) => {
          if (!post.isIntersecting) {
            lottiePlayer.pause();
          } else if (Awful.animationsPaused) {
            Awful.pauseWhileInactive(lottiePlayer);
          } else {
            lottiePlayer.play();
          }
        });
      });
    }, ghostConfig);

    const postElements = document.querySelectorAll(SELECTORS.POST_ELEMENTS);
    postElements.forEach((post) => {
      Awful.ghostLottieObserver.observe(post);
    });
  }

  // Image loading and retry handling (works regardless of ghost feature being enabled)
  Awful.applyTimeoutToLoadingImages();
  Awful.setupRetryHandler();
  Awful.setupLazyImageErrorHandling();

  // Tweet retry handling
  Awful.setupTweetRetryHandler();

  // Set up lazy-loading IntersectionObserver for tweet embeds
  // Tweets are loaded before entering the viewport based on LAZY_LOAD_LOOKAHEAD_DISTANCE
  // Disconnect previous observer if it exists (prevents memory leak on re-render)
  if (Awful.tweetLazyLoadObserver) {
    Awful.tweetLazyLoadObserver.disconnect();
  }

  const lazyLoadConfig = {
    root: null,
    rootMargin: `${LAZY_LOAD_LOOKAHEAD_DISTANCE} 0px`,
    threshold: INTERSECTION_THRESHOLD_MIN,
  };

  Awful.tweetLazyLoadObserver = new IntersectionObserver(function(entries) {
    entries.forEach((entry) => {
      if (entry.isIntersecting) {
        Awful.embedTweetNow(entry.target);
      }
    });
  }, lazyLoadConfig);

  // Observe all post elements for lazy loading
  const posts = document.querySelectorAll(SELECTORS.POST_ELEMENTS);
  posts.forEach((post) => {
    Awful.tweetLazyLoadObserver.observe(post);
  });

  // Notify native side when tweets are loaded
  if (window.twttr) {
    twttr.ready(function() {
      if (webkit.messageHandlers.didFinishLoadingTweets) {
        twttr.events.bind('loaded', function() {
          webkit.messageHandlers.didFinishLoadingTweets.postMessage({});
        });
      }
    });
  }

  } finally {
    // Always reset flag, even if an error occurs
    Awful.embedTweetsInProgress = false;
  }
};

// Image load progress tracker
Awful.imageLoadTracker = {
    loaded: 0,
    total: 0,

    initialize: function(totalCount) {
        this.loaded = 0;
        this.total = totalCount;
        this.reportProgress(); // Always report - Swift side handles zero case correctly
    },

    incrementLoaded: function() {
        this.loaded++;
        this.reportProgress();
    },

    reportProgress: function() {
        if (window.webkit?.messageHandlers?.imageLoadProgress) {
            webkit.messageHandlers.imageLoadProgress.postMessage({
                loaded: this.loaded,
                total: this.total,
                complete: this.loaded >= this.total
            });
        }
    }
};

/**
 * Watches the eagerly-loading post content images (smilies, avatars, and lazy
 * images excluded) and tracks their progress for the loading view.
 */
Awful.applyTimeoutToLoadingImages = function() {
    const loadingImages = document.querySelectorAll(SELECTORS.LOADING_IMAGES);

    // Attachments and data URLs load through other means, so they don't count toward progress.
    const initialImages = Array.from(loadingImages).filter(img =>
        !img.src.includes('attachment.php') && !img.src.startsWith('awful-attachment:') && !img.src.startsWith('data:')
    );

    Awful.imageLoadTracker.initialize(initialImages.length);

    // Clear all existing timers before resetting array to prevent orphaned intervals
    if (Awful.imageTimeoutCheckers) {
        Awful.imageTimeoutCheckers.forEach(timer => clearInterval(timer));
    }
    Awful.imageTimeoutCheckers = [];

    initialImages.forEach((img, index) => {
        Awful.monitorImageLoad(img, `img-init-${index}`, () => Awful.imageLoadTracker.incrementLoaded());
    });
};

/**
 * Watches one image until it loads or fails, replacing it with a dead-image
 * badge on genuine failure only. Calls onSettled exactly once: on load, on
 * failure, or after the timeout window — but the timeout never destroys a
 * still-downloading image; it only settles the progress tracker and leaves the
 * image to finish (or fail) on its own.
 */
Awful.monitorImageLoad = function(img, imageID, onSettled) {
    const imageURL = img.src;

    // img.complete is true for both successfully loaded AND failed images
    // We discriminate using naturalHeight: >0 means success, ===0 means failure
    if (img.complete && img.naturalHeight !== 0) {
        onSettled();
        return;
    }

    // Track settlement (progress) separately from failure (badge): a timeout
    // settles progress but must not stop a later genuine failure from badging.
    let settled = false;
    let failed = false;

    const settle = () => {
        if (settled) { return; }
        settled = true;
        onSettled();
    };

    const handleFailure = () => {
        if (failed) { return; }
        failed = true;
        Awful.replaceWithDeadImageBadge(img, imageURL, imageID);
        settle();
    };

    let checkCount = 0;
    const maxChecks = IMAGE_LOAD_TIMEOUT_CONFIG.maxImageChecks;
    const checkInterval = IMAGE_LOAD_TIMEOUT_CONFIG.connectionTimeout;

    const timeoutChecker = setInterval(() => {
        checkCount++;

        if (img.complete && img.naturalHeight !== 0) {
            clearInterval(timeoutChecker);
            settle();
            return;
        }

        if (img.complete && img.naturalHeight === 0) {
            clearInterval(timeoutChecker);
            handleFailure();
            return;
        }

        // Still downloading after the timeout window: settle the progress
        // tracker so the loading view isn't held up, but keep the image and its
        // load/error listeners — slow is not dead.
        if (checkCount >= maxChecks) {
            clearInterval(timeoutChecker);
            settle();
        }
    }, checkInterval);

    if (!Awful.imageTimeoutCheckers) {
        Awful.imageTimeoutCheckers = [];
    }
    Awful.imageTimeoutCheckers.push(timeoutChecker);

    // The interval only polls; load/error events settle immediately.
    img.addEventListener('load', () => {
        clearInterval(timeoutChecker);
        settle();
    }, { once: true });

    img.addEventListener('error', () => {
        clearInterval(timeoutChecker);
        handleFailure();
    }, { once: true });
};

/**
 * Endless-scroll-scoped counterpart to applyTimeoutToLoadingImages and
 * setupLazyImageErrorHandling: watches images inside the given elements only,
 * without resetting the initial-load progress tracker or tearing down the
 * timers and listeners of images that are already being watched.
 */
Awful.monitorAppendedContentImages = function(elements) {
    Awful.appendedImageCount = Awful.appendedImageCount || 0;

    elements.forEach(function(el) {
        if (!el.querySelectorAll) { return; }

        el.querySelectorAll(SELECTORS.LOADING_IMAGES).forEach(function(img) {
            if (img.src.includes('attachment.php') || img.src.startsWith('awful-attachment:') || img.src.startsWith('data:')) { return; }
            Awful.appendedImageCount++;
            // Appended pages arrive long after the loading view is gone, so skip the progress tracker.
            Awful.monitorImageLoad(img, `img-append-${Awful.appendedImageCount}`, function() {});
        });

        el.querySelectorAll('section.postbody img[loading="lazy"]').forEach(function(img) {
            Awful.appendedImageCount++;
            Awful.watchLazyImage(img, `lazy-append-${Awful.appendedImageCount}`);
        });
    });
};

/**
 * Setup retry click handler (using event delegation) - call once on page load.
 * Allows users to retry loading failed images.
 */
Awful.setupRetryHandler = function() {
    // Remove old event listener if it exists (prevents memory leak on page re-render)
    if (Awful.retryClickHandler) {
        document.removeEventListener('click', Awful.retryClickHandler);
    }

    // Define handler function and store reference for cleanup
    Awful.retryClickHandler = function(event) {
        const retryLink = event.target;
        if (retryLink.hasAttribute('data-retry-image')) {
            event.preventDefault();

            const imageURL = retryLink.getAttribute('data-retry-image');
            const container = retryLink.closest('.dead-embed-container');

            if (container) {
                // Update retry link to show "Retrying..." state
                retryLink.textContent = 'Retrying...';
                retryLink.style.pointerEvents = 'none';  // Disable clicking during retry

                // Create new image element with native browser loading
                const successImg = document.createElement('img');
                successImg.setAttribute('alt', '');

                // Handle successful load
                successImg.addEventListener('load', () => {
                    // Replace the dead badge container with the successful image
                    container.parentNode.replaceChild(successImg, container);
                }, { once: true });

                // Handle load failure
                successImg.addEventListener('error', (error) => {
                    // FAILED - restore retry button with "Failed" feedback
                    console.error(`Retry failed: ${error.message || 'Unknown error'} - ${imageURL}`);

                    retryLink.textContent = 'Retry Failed - Try Again';
                    retryLink.style.pointerEvents = 'auto';  // Re-enable clicking

                    // Reset to just "Retry" after configured delay
                    setTimeout(() => {
                        if (retryLink.textContent === 'Retry Failed - Try Again') {
                            retryLink.textContent = 'Retry';
                        }
                    }, IMAGE_LOAD_TIMEOUT_CONFIG.retryResetDelay);
                }, { once: true });

                // Start loading (native browser handles everything)
                successImg.src = imageURL;
            }
        }
    };

    // Register the event listener with stored reference
    document.addEventListener('click', Awful.retryClickHandler, { once: false });
};

/**
 * Sets up a click event listener for retrying failed tweet embeds.
 * Uses shared fetchTweetOEmbed helper for consistent timeout and error handling.
 */
Awful.setupTweetRetryHandler = function() {
    // Remove old event listener if it exists (prevents memory leak on page re-render)
    if (Awful.tweetRetryClickHandler) {
        document.removeEventListener('click', Awful.tweetRetryClickHandler);
    }

    // Define handler function and store reference for cleanup
    Awful.tweetRetryClickHandler = function(event) {
        const button = event.target;
        if (button.hasAttribute('data-retry-tweet')) {
            event.preventDefault();

            const tweetID = button.getAttribute('data-retry-tweet');
            const tweetURL = button.getAttribute('data-tweet-url');
            const deadContainer = button.closest('.dead-tweet-container');

            if (!deadContainer || !deadContainer.parentNode) {
                return;
            }

            // Validate URL is actually a Twitter/X URL (security check)
            if (!tweetURL.match(/^https?:\/\/(www\.)?(twitter\.com|x\.com)\//)) {
                console.error('Invalid tweet URL for retry:', tweetURL);
                return;
            }

            // Disable button during retry
            button.disabled = true;
            button.textContent = 'Retrying...';

            // Create loading indicator
            const loadingDiv = document.createElement('div');
            loadingDiv.className = 'tweet-loading';
            loadingDiv.textContent = 'Loading tweet...';
            deadContainer.parentNode.replaceChild(loadingDiv, deadContainer);

            // Use shared fetch function
            Awful.fetchTweetOEmbed(
                tweetID,
                // onSuccess
                function(data, tweetID) {
                    if (loadingDiv.parentNode) {
                        const div = document.createElement('div');
                        div.classList.add('tweet');
                        div.innerHTML = data.html;
                        loadingDiv.parentNode.replaceChild(div, loadingDiv);

                        // Load Twitter widgets (using shared function)
                        Awful.loadTwitterWidgetsForEmbeds();
                    }
                },
                // onFailure
                function(reason, tweetID) {
                    // Show dead badge again using shared function
                    if (loadingDiv.parentNode) {
                        Awful.showDeadTweetBadge(tweetID, tweetURL, loadingDiv);
                    }
                }
            );
        }
    };

    // Register the event listener with stored reference
    document.addEventListener('click', Awful.tweetRetryClickHandler, { once: false });
};

/**
 * Cleanup function to remove retry click handler and prevent memory leaks.
 * Should be called when the view is destroyed or navigating away from the page.
 */
Awful.cleanupRetryHandler = function() {
    if (Awful.retryClickHandler) {
        document.removeEventListener('click', Awful.retryClickHandler);
        Awful.retryClickHandler = null;
    }
};

/**
 * Sets up error handling for lazy-loaded images (those with loading="lazy" attribute),
 * displaying a dead image badge when a load attempt fails.
 */
Awful.setupLazyImageErrorHandling = function() {
    const lazyImages = document.querySelectorAll('section.postbody img[loading="lazy"]');

    lazyImages.forEach((img, index) => {
        Awful.watchLazyImage(img, `lazy-error-${index}`);
    });
};

/**
 * Cleanup function to clear all image timeout interval timers.
 * Prevents timers from running after page navigation or view destruction.
 */
Awful.cleanupImageTimers = function() {
    if (Awful.imageTimeoutCheckers) {
        Awful.imageTimeoutCheckers.forEach(timer => clearInterval(timer));
        Awful.imageTimeoutCheckers = [];
    }
};

/**
 * Cleanup function to clear all tweet embedding timeout timers.
 * Prevents timers from running after page navigation or view destruction.
 */
Awful.cleanupTweetTimers = function() {
    if (Awful.tweetEmbedTimeouts) {
        Awful.tweetEmbedTimeouts.forEach(function(timeoutId) {
            clearTimeout(timeoutId);
        });
        Awful.tweetEmbedTimeouts = [];
    }
};

/**
 * Cleanup function to disconnect all IntersectionObservers and prevent memory leaks.
 * Should be called when the view is destroyed or navigating away from the page.
 */
Awful.cleanupObservers = function() {
    if (Awful.ghostLottieObserver) {
        Awful.ghostLottieObserver.disconnect();
        Awful.ghostLottieObserver = null;
    }
    if (Awful.tweetLazyLoadObserver) {
        Awful.tweetLazyLoadObserver.disconnect();
        Awful.tweetLazyLoadObserver = null;
    }

    Awful.cleanupImageTimers();
    Awful.cleanupTweetTimers();
};

Awful.tweetTheme = function() {
  return document.body.dataset.tweetTheme;
}

Awful.setTweetTheme = function(newTheme) {
  document.body.dataset.tweetTheme = newTheme;
  Awful.updateEmbeddedTweetThemes();
  Awful.updateBlueskyColorMode();
}

/**
 Reloads any embedded tweets whose theme doesn't match the current tweet theme.
 */
Awful.updateEmbeddedTweetThemes = function() {
  const theme = Awful.tweetTheme() === 'dark' ? 'dark' : 'light';
  // Tweets that widgets.js hasn't rendered yet take their theme from this attribute.
  for (const blockquote of document.querySelectorAll('blockquote.twitter-tweet')) {
    blockquote.dataset.theme = theme;
  }
  for (const iframe of document.querySelectorAll('iframe[data-tweet-id]')) {
    let src;
    try {
      src = new URL(iframe.src);
    } catch (error) {
      continue;
    }
    if (src.searchParams.get('theme') === theme) {
      continue;
    }
    src.searchParams.set('theme', theme);
    iframe.src = src.toString();
  }
};

/**
 The Bluesky embed color mode (`light` or `dark`) matching the theme's tweet theme.
 */
Awful.blueskyColorMode = function() {
  return Awful.tweetTheme() === 'dark' ? 'dark' : 'light';
};

/**
 Reloads any embedded Bluesky posts whose color mode doesn't match the current theme.
 */
Awful.updateBlueskyColorMode = function() {
  const colorMode = Awful.blueskyColorMode();
  // Embeds that embed.js hasn't scanned yet.
  for (const blockquote of document.querySelectorAll('blockquote[data-bluesky-uri]')) {
    blockquote.dataset.blueskyEmbedColorMode = colorMode;
  }
  for (const iframe of document.querySelectorAll('iframe[data-bluesky-id]')) {
    let src;
    try {
      src = new URL(iframe.src);
    } catch (error) {
      continue;
    }
    if (src.searchParams.get('colorMode') === colorMode) {
      continue;
    }
    src.searchParams.set('colorMode', colorMode);
    iframe.src = src.toString();
  }
};


/**
 Loads Twitter's widgets.js into the document. In the meantime, makes `window.twttr.ready()` available so you can prepare a callback for when widgets.js finishes loading:

     twttr.ready(function() {
       alert("widgets.js has loaded (or was already loaded)");
     });

 It's ok to call this function multiple times. It only loads widgets.js once.
 */
Awful.loadTwitterWidgets = function() {
  if (document.getElementById('twitter-wjs')) {
    return;
  }

  var script = document.createElement('script');
  script.id = 'twitter-wjs';
  script.src = "https://platform.twitter.com/widgets.js";

  // Add error handler for widgets.js load failure
  script.onerror = function() {
    console.error('Failed to load Twitter widgets.js');
    // Set flag to prevent queuing more callbacks
    if (window.twttr) {
      window.twttr._failed = true;
    }
  };

  document.body.appendChild(script);

  window.twttr = {
    _e: [],
    _failed: false,  // Track load failure
    ready: function(f) {
      if (window.twttr._failed) {
        console.warn('Twitter widgets.js failed to load, skipping callback');
        return;
      }
      twttr._e.push(f);
    }
  };
};


/**
 Scrolls the document past a fraction of the document.

 @param {number} fraction - A number between 0 and 1, where 0 is the top of the document and 1 is the bottom.
 */
Awful.jumpToFractionalOffset = function(fraction) {
  var target = document.body.scrollHeight * fraction;

  // Land on the same post as the fraction does now, but with it and every post above it at their real heights. See `Awful.measurePosts`.
  var posts = Array.from(document.querySelectorAll(SELECTORS.POST_ELEMENTS));
  for (var i = 0; i < posts.length; i++) {
    var rect = posts[i].getBoundingClientRect();
    var top = rect.top + window.scrollY;
    if (top + rect.height > target) {
      // Above the post (say, in the page header) stays the same distance above it; within it, the same fraction of the way through.
      var offsetIntoPost = target - top;
      var fractionIntoPost = rect.height > 0 ? offsetIntoPost / rect.height : 0;
      Awful.measurePosts(posts.slice(0, i + 1));
      rect = posts[i].getBoundingClientRect();
      top = rect.top + window.scrollY;
      target = offsetIntoPost <= 0 ? top + offsetIntoPost : top + rect.height * fractionIntoPost;
      break;
    }
  }

  window.scroll(0, target);
};


/**
 Handles any click event, including:

     * Loading linkified images.
     * Revealing spoilers.
     * Collapsing and expanding quotes.

 @param {Event} event - A click event.
 */
Awful.handleClickEvent = function(event) {

  // We'll be using these in a couple places.
  var gifWrapper = event.target.closest('.gif-wrap');
  var spoiler = event.target.closest('.bbc-spoiler');
  var quoteHeader = event.target.closest('.bbc-block.collapsible > h4');
  // A collapsed quote's body, unless it's behind a hidden spoiler (which takes the tap to reveal it).
  var collapsedQuoteBody = event.target.closest('.bbc-block.collapsed > blockquote');
  if (collapsedQuoteBody && !Awful.isSpoiled(collapsedQuoteBody)) {
    collapsedQuoteBody = null;
  }

  // Tap a collapsible quote's header or arrow (but not its "so-and-so posted:" link) to collapse or expand it. A quote in a revealed spoiler takes the tap, rather than hiding the spoiler again.
  if (quoteHeader && !event.target.closest('a') && Awful.isSpoiled(quoteHeader)) {
    var quote = quoteHeader.parentElement;
    var collapsed = !quote.classList.contains('collapsed');
    Awful.setQuoteCollapsed(quote, collapsed, true);
    // Lets the app play haptic feedback for the tap, where it wants to.
    var didToggleQuoteHandler = window.webkit?.messageHandlers?.didToggleQuoteCollapsed;
    if (didToggleQuoteHandler) {
      didToggleQuoteHandler.postMessage({ "collapsed": collapsed });
    }
    event.preventDefault();
    return;
  }

  // Tap a spoiler in a collapsed quote's body (links and all) to expand the quote. A long spoiler can cover the whole body, so revealing it instead would leave nowhere to tap. Once the quote is expanded, its spoilers work as usual.
  if (collapsedQuoteBody && spoiler && collapsedQuoteBody.contains(spoiler)) {
    Awful.setQuoteCollapsed(collapsedQuoteBody.parentElement, false, true);
    event.preventDefault();
    return;
  }

  // Toggle spoilers on tap. A tap on a collapsed quote in a revealed spoiler goes to the quote (below) instead.
  if (spoiler && !collapsedQuoteBody) {
    var isSpoiled = spoiler.classList.contains('spoiled');

    if (isSpoiled && gifWrapper) {
      Awful.toggleGIF(gifWrapper);
      event.preventDefault();
      return;
    }

    var nearestLink = event.target.closest('a, [data-awful-linkified-image]');
    var isLink = !!nearestLink;

    if (!(isLink && isSpoiled)) {
        spoiler.classList.toggle("spoiled");
        Awful.didToggleSpoiler(spoiler);
        event.preventDefault();
    } else if (isLink && !isSpoiled) {
        event.preventDefault();
    }
    return;
  }

  // Show linkified images on tap.
  var link = event.target;
  if (link.hasAttribute('data-awful-linkified-image')) {
    var img = document.createElement('img');
    img.setAttribute('alt', "");
    img.setAttribute('border', "0");
    img.setAttribute('src', link.textContent);

    link.parentNode.replaceChild(img, link);

    event.preventDefault();
    return;
  }

  // Tap on poster's username or avatar to reveal actions on the poster.
  var usernameOrAvatar = event.target.closest('.username, .avatar');
  var didTapAuthorHandler = window.webkit.messageHandlers.didTapAuthorHeader;
  if (usernameOrAvatar && didTapAuthorHandler) {
    var postIndex = Awful.postIndexOfElement(usernameOrAvatar);
    if (postIndex !== null) {
      var frame = Awful.frameOfElement(usernameOrAvatar);
      didTapAuthorHandler.postMessage({
          "frame": frame,
          "postIndex": postIndex
      });

      event.preventDefault();
      return;
    }
  }

  // Tap on action button to reveal actions on the post.
  var button = event.target.closest('button.action-button');
  var postIndex;
  if (button && (postIndex = Awful.postIndexOfElement(button)) !== null) {
    var frame = Awful.frameOfElement(button);

    window.webkit.messageHandlers.didTapPostActionButton.postMessage({
        "frame": frame,
        "postIndex": postIndex
    });

    event.preventDefault();
    return;
  }

  // Tap a gif-wrapper to toggle playing the gif.
  if (gifWrapper) {
    Awful.toggleGIF(gifWrapper);
    event.preventDefault();
    return;
  }

  // Tap anywhere else in a collapsed quote's body to expand it. Links and videos keep their taps, except on the faded last line, where they're hard to make out.
  if (collapsedQuoteBody) {
    var onLastLine = event.clientY >= collapsedQuoteBody.getBoundingClientRect().bottom - Awful.lineHeightOf(collapsedQuoteBody);
    if (onLastLine || !event.target.closest('a, video')) {
      Awful.setQuoteCollapsed(collapsedQuoteBody.parentElement, false, true);
      event.preventDefault();
      return;
    }
  }
};


/**
 An element's frame in web view coordinates.
 @typedef ElementRect
 @type {object}
 @property {number} x - The horizontal component of the rectangle's origin.
 @property {number} y - The vertical component of the rectangle's origin.
 @property {number} width - The width of the rectangle.
 @property {number} height - The height of the rectangle.
 */


/**
 Returns the frame of an element in the web view's coordinate system.

 @param {Element} element - An element in the document.
 @returns {ElementRect} The element's frame, or a rectangle with zero area if the element's border boxes are all empty.
 */
Awful.frameOfElement = function(element) {
  var rect = element.getBoundingClientRect();
  return {
    "x": rect.left,
    "y": rect.top,
    "width": rect.width,
    "height": rect.height
  };
};


/**
 Machinery to show and periodically refresh a "flag" image at the top of the page. Since these seem limited to FYAD, we call them FYAD flags. The actual fetching gets done on the native-side for CORS reasons. Since there's a few functions and a couple properties involved, we'll store them in a handy object.
 */
Awful.fyadFlag = {
  fetchFlag: function() {
    window.webkit.messageHandlers.fyadFlagRequest.postMessage({});
  },

  setFlag: function(flag) {
    if (flag.src && flag.title) {
      var img = document.createElement('img');
      img.setAttribute('src', flag.src);
      img.setAttribute('title', flag.title);

      var div = document.getElementById('fyad-flag');
      if (!div) {
        div = document.createElement('div');
        div.setAttribute('id', 'fyad-flag');
        document.getElementById('posts').insertAdjacentElement('afterbegin', div);
      }

      while (div.firstChild) {
        div.firstChild.remove();
      }
      div.appendChild(img);

      Awful.fyadFlag.timer = setTimeout(Awful.fyadFlag.fetchFlag, 60000);

    } else if (Awful.fyadFlag.didStart) {
      console.log("did not receive an FYAD flag; will retry later");

      Awful.fyadFlag.timer = setTimeout(Awful.fyadFlag.fetchFlag, 60000);
    }
  },

  startFetching: function() {
    Awful.fyadFlag.didStart = true;

    Awful.fyadFlag.fetchFlag();
  }
};


/**
 Starts/stops a wrapped GIF playing.

 @param {Element} gifWrapper - An element wrapping a GIF.
 */
Awful.toggleGIF = function(gifWrapper) {
  var img = gifWrapper.querySelector('img.posterized');
  if (!img) { return; }

  if (gifWrapper.classList.contains('playing')) {
    var posterURL = img.getAttribute('data-poster-url');
    var gifURL = img.getAttribute('src');

    gifWrapper.classList.remove('playing');
    img.setAttribute('data-original-url', gifURL);
    img.setAttribute('src', posterURL);
  } else if (gifWrapper.classList.contains('loading')) {
    // Just wait for the load to happen.
  } else {
    gifWrapper.classList.add('loading');

    var posterURL = img.getAttribute('src');
    var gifURL = img.getAttribute('data-original-url');

    var cacheWarmer = document.createElement('img');
    cacheWarmer.onload = function() {
      img.setAttribute('src', gifURL);
      img.setAttribute('data-poster-url', posterURL);
      gifWrapper.classList.add('playing');
      gifWrapper.classList.remove('loading');
    };
    cacheWarmer.onerror = function() {
      img.classList.remove('loading');
    };
    cacheWarmer.src = gifURL;
  }
};


/**
 Returns a rectangle (in the web view's coordinate system) that encompasses each frame of the provided elements.

 @param {Element[]|NodeList} elements - An array or a NodeList of elements.
 @returns {ElementRect} A frame that encompasses all of the elements, or null if elements is empty.
 */
Awful.unionFrameOfElements = function(elements) {
  var union = null;
  Array.prototype.forEach.call(elements, function(el) {
    var rect = Awful.frameOfElement(el);

    if (!union) {
      union = rect;
      return;
    }

    var left = Math.min(rect.x, union.x);
    var top = Math.min(rect.y, union.y);
    var right = Math.max(rect.x + rect.width, union.x + union.width);
    var bottom = Math.max(rect.y + rect.height, union.y + union.height);
    union = {
      "x": left,
      "y": top,
      "width": right - left,
      "height": bottom - top
    };
  });

  return union;
};


/**
 @typedef InterestingLink
 @type {object}
 @property {ElementRect} frame - Where the link is in web view coordinates.
 @property {string} url - The interesting link's destination.
*/

/**
 Interesting things in the webview. May have none, some, or all of its properties populated.
 @typedef InterestingElements
 @type {object}
 @property {boolean} [hasUnspoiledLink] - true when there's an unspoiled link we shouldn't inadvertently reveal.
 @property {string} [postContainerElement] - One of "header", "postbody", "footer" depending on where the element is within the post. For example, a user's avatar will have this set to "header".
 @property {ElementRect} [spoiledImageFrame] - Where the image is in web view coordinates.
 @property {string} [spoiledImageTitle] - The title of an image visible to the user. For smilies, contains the text used to insert the smilie into a post.
 @property {string} [spoiledImageURL] - A URL pointing to an image that's visible to the user.
 @property {InterestingLink} [spoiledLink] - A text link visible to the user.
 @property {InterestingLink} [spoiledVideo] - A video embed visible to the user.
 @property {string} [userID] - The ID of the post's author, when the element is within a post header that carries a `userid-N` class.
 */

/**
 @param {number} x - The x coordinate of the point of curiosity, in web view coordinates.
 @param {number} y - The y coordinate of the point of curiosity, in web view coordinates.
 @returns {InterestingElements} Anything interesting found at the given point that may warrant further interaction.
 */
Awful.interestingElementsAtPoint = function(x, y) {
  var interesting = {};
  var elementAtPoint = document.elementFromPoint(x, y);
  if (!elementAtPoint) {
    return interesting;
  }

  const header = elementAtPoint.closest('header');
  if (header) {
    interesting.postContainerElement = 'header';
    const userClass = [...header.classList].find(x => x.startsWith("userid-"));
    interesting.userID = userClass?.split("-")[1];
  } else if (elementAtPoint.closest('section.postbody')) {
    interesting.postContainerElement = 'postbody';
  } else if (elementAtPoint.closest('footer')) {
    interesting.postContainerElement = 'footer';
  }

  var img = elementAtPoint.closest('img:not(button img)');
  if (img && Awful.isSpoiled(img)) {
    interesting.spoiledImageTitle = img.getAttribute('title');
    if (img.classList.contains('posterized')) {
      interesting.spoiledImageURL = img.dataset.originalUrl;
    } else {
      // Attachments are served via the awful-attachment scheme; surface the real https URL instead.
      interesting.spoiledImageURL = img.dataset.awfulAttachmentUrl || img.getAttribute('src');
    }
    interesting.spoiledImageFrame = Awful.frameOfElement(img);
  }

  var a = elementAtPoint.closest('a[href]');
  if (a) {
    if (Awful.isSpoiled(a)) {
      interesting.spoiledLink = {
        frame: Awful.frameOfElement(a),
        url: a.getAttribute('href')
      };
    } else {
      interesting.hasUnspoiledLink = true;
    }
  }

  var video = elementAtPoint.closest('iframe[src], video[src]');
  if (video && Awful.isSpoiled(video)) {
    var src = video.getAttribute('src');
    if (src) {
      interesting.spoiledVideo = {
        frame: Awful.frameOfElement(video),
        url: src
      };
    }
  }

  return interesting;
};


/**
 @returns {boolean} true when the element (or any ancestor) is unspoiled; that is, the element is visible to the user and is not hidden behind spoiler bars.
 */
Awful.isSpoiled = function(element) {
  var spoiler = element.closest('.bbc-spoiler');
  return !spoiler || spoiler.classList.contains('spoiled');
};


/**
 Updates what depends on a spoiler's size after it's revealed or hidden. A hidden spoiler's images take no space (and load that way), so the collapsible quotes in or around it need their collapsed lines counted again.
 */
Awful.didToggleSpoiler = function(spoiler) {
  spoiler.querySelectorAll('.bbc-block.collapsible').forEach(function(quote) {
    Awful.updateQuoteCollapsedLines(quote);
  });
  for (var quote = spoiler.closest('.bbc-block.collapsible'); quote; quote = quote.parentElement.closest('.bbc-block.collapsible')) {
    Awful.updateQuoteCollapsedLines(quote);
  }
  Awful.redrawMeasuredPostsContaining([spoiler]);
};


/**
 Scrolls the identified post into view, accounting for the navigation bar inset
 (`topOffset`) and animating when `animated` is true. A post that isn't in the
 document leaves the scroll position alone: callers that add posts (revealing
 Previous Posts, say) wait for them to land before jumping, and a hash fallback
 here would only scroll the reader to the top of the page (setting
 `location.hash` to "" does that, and a fragment with no element never scrolls
 later when the element arrives).

 The post then settles: for a while after the jump, content above it finishing (images in posts revealed by Previous Posts or appended by endless scroll) is corrected for so the post stays put. See `Awful.keepViewportSteady`.

 Returns true when the post sits so near the top of the document that framing it asks for a position at or above the top, which the scroll clamps to the top. False otherwise, including when the post isn't in the document.
 */
Awful.jumpToPostWithID = function(postID, animated, topOffset) {
  var post = document.getElementById(postID);
  if (!post) {
    return false;
  }

  Awful.renderPostsAbove(post);

  var rect = post.getBoundingClientRect();
  var scrollTop = window.pageYOffset || document.documentElement.scrollTop;
  var targetPosition = rect.top + scrollTop - (topOffset || 0);

  Awful.settlingJump = { post: post, topOffset: topOffset || 0, until: performance.now() + SETTLING_JUMP_WINDOW };
  if (animated) {
    Awful.beginSmoothScroll(targetPosition);
  } else {
    Awful.smoothScrollTarget = null;
    Awful.scrollProgrammatically(function() { window.scrollTo(0, targetPosition); });
  }
  return targetPosition <= 0;
};


/**
 Runs `scroll`, which sets the scroll position, and notes when, so that the scroll events it causes aren't mistaken for the reader scrolling (see the scroll listener below).
 */
Awful.scrollProgrammatically = function(scroll) {
  Awful.lastProgrammaticScrollTime = performance.now();
  scroll();
  Awful.lastProgrammaticScrollY = window.scrollY;
};

/**
 Starts a smooth scroll to `top` and remembers where it's headed until it gets there (or the reader takes over), so that `Awful.keepViewportSteady` can move the destination along with any content that grows above it mid-animation rather than cutting the animation short.
 */
Awful.beginSmoothScroll = function(top) {
  var maxTop = Math.max(0, document.documentElement.scrollHeight - window.innerHeight);
  Awful.smoothScrollTarget = Math.max(0, Math.min(top, maxTop));
  Awful.scrollProgrammatically(function() { window.scrollTo({ top: Awful.smoothScrollTarget, behavior: 'smooth' }); });
};

/**
 Forgets the settling jump: the reader (or the app) has moved on, and holding the post in place would fight them.
 */
Awful.cancelSettlingJump = function() {
  Awful.settlingJump = null;
  Awful.smoothScrollTarget = null;
};

// A smooth scroll has arrived once the position reaches its destination. A scroll that isn't one of ours (no programmatic scroll lately, no animation in flight, position not where we left it) is the reader or the app scrolling, and ends the settling.
window.addEventListener('scroll', function() {
  if (Awful.smoothScrollTarget !== null && Awful.smoothScrollTarget !== undefined) {
    if (Math.abs(window.scrollY - Awful.smoothScrollTarget) <= 1) {
      Awful.smoothScrollTarget = null;
      Awful.lastProgrammaticScrollY = window.scrollY;
    }
    return;
  }
  if (Awful.settlingJump && performance.now() - (Awful.lastProgrammaticScrollTime || 0) > FOREIGN_SCROLL_GRACE && Math.abs(window.scrollY - (Awful.lastProgrammaticScrollY || 0)) > 1) {
    Awful.cancelSettlingJump();
  }
}, { passive: true });

['touchstart', 'wheel', 'keydown'].forEach(function(type) {
  document.addEventListener(type, Awful.cancelSettlingJump, { passive: true, capture: true });
});


/**
 Keeps what the reader is looking at where it is after content above the viewport has grown or shrunk by `delta`. WebKit's scroll anchoring doesn't cover these changes (it isn't correcting anything in the posts view as of iOS 26), so this is the posts view's own: see `Awful.redrawMeasuredPostsContaining`.

 Corrections are applied once per animation frame, before that frame is painted, so nothing shows up out of place. While a jump is settling, the correction is whatever puts the jumped-to post back where the jump left it, rather than the sum of the deltas: WKWebView's scroll position is agreed between two processes, and when several things load within a few frames a programmatic scroll can be undone by a stale position coming back, or a post laid out at its new height before it could be measured. The post's actual position is the truth, so corrections are checked against it over the following frames too.

 A smooth scroll still on its way to a post has its destination moved instead, so it lands on the post rather than stopping short of it.
 */
Awful.keepViewportSteady = function(delta) {
  Awful.pendingViewportCorrection = (Awful.pendingViewportCorrection || 0) + (delta || 0);
  if (!Awful.pendingViewportCorrection && !Awful.settlingJump) { return; }
  if (Awful.viewportCorrectionFrame) { return; }
  Awful.viewportCorrectionFrame = requestAnimationFrame(function() {
    Awful.viewportCorrectionFrame = null;
    var correction = Awful.pendingViewportCorrection || 0;
    Awful.pendingViewportCorrection = 0;
    var offset = Awful.settlingJumpOffset();
    if (offset !== null) {
      correction = offset;
    }
    if (Math.abs(correction) < 0.5) { return; }
    if (Awful.smoothScrollTarget !== null && Awful.smoothScrollTarget !== undefined) {
      Awful.beginSmoothScroll(Awful.smoothScrollTarget + correction);
    } else if (offset !== null) {
      Awful.putSettlingJumpBack(offset);
    } else {
      Awful.scrollProgrammatically(function() { window.scrollBy(0, correction); });
    }
    Awful.verifySettlingJump(SETTLING_VERIFY_FRAMES);
  });
};

/**
 How far the settling jump's post has drifted from where the jump put it, or null when no jump is settling (none was made, it has lapsed, its post is gone) or it's still on its way there.
 */
Awful.settlingJumpOffset = function() {
  var jump = Awful.settlingJump;
  if (!jump) { return null; }
  if (!jump.post.isConnected || performance.now() > jump.until) {
    Awful.settlingJump = null;
    return null;
  }
  if (Awful.smoothScrollTarget !== null && Awful.smoothScrollTarget !== undefined) { return null; }
  return jump.post.getBoundingClientRect().top - jump.topOffset;
};

/**
 Checks, on each of the next `frames` animation frames, that the settling jump's post is still where the jump put it, and scrolls it back if not. A correction (or the jump itself) can be undone a few frames later by a stale scroll position coming back from the other process; this catches that. Stops early if the jump stops settling.
 */
Awful.verifySettlingJump = function(frames) {
  if (frames <= 0 || !Awful.settlingJump) { return; }
  requestAnimationFrame(function() {
    var offset = Awful.settlingJumpOffset();
    if (offset !== null && Math.abs(offset) >= 0.5) {
      Awful.putSettlingJumpBack(offset);
    }
    Awful.verifySettlingJump(frames - 1);
  });
};

/**
 Scrolls the settling jump's post back to where the jump put it, given how far it has drifted (`Awful.settlingJumpOffset`).

 The scroll is to an absolute position, never by the offset. The offset is measured against this process's scroll position, which can be a stale one the other process has already moved past. A relative scroll is applied to the position that process has, so it lands twice as far as it should, and the next check sees it overshoot the other way. The post's place in the document is the same however stale the scroll position, so scrolling to it is right either way, and repeating it changes nothing.
 */
Awful.putSettlingJumpBack = function(offset) {
  var target = window.scrollY + offset;
  Awful.scrollProgrammatically(function() { window.scrollTo(0, target); });
};


/**
 Draws, once, every post above `post` that hasn't been drawn yet. See `Awful.measurePosts`.
 */
Awful.renderPostsAbove = function(post) {
  var above = [];
  for (var sibling = post.previousElementSibling; sibling; sibling = sibling.previousElementSibling) {
    if (sibling.matches(SELECTORS.POST_ELEMENTS)) {
      above.push(sibling);
    }
  }
  Awful.measurePosts(above);
};


/**
 Draws, once, each of `posts` that hasn't been drawn yet.

 Posts use `content-visibility: auto`, so a post that has never been on screen sits at a placeholder height until it's drawn. Landing partway down the page (or having posts put back above the reader) and then scrolling up would draw those posts on the way, and each one changing height above the viewport shoves the reader's content down (WebKit doesn't correct for it mid-drag). Drawing them up front means the layout is already right before the reader scrolls.

 The layout is correct immediately, so the caller can measure straight away. WebKit only records a post's real height (which `contain-intrinsic-height: auto` then keeps using once the post is skipped again) during a rendering update, so each post stays drawn until two animation frames have passed. If frames are throttled (say, the render view is hidden), the posts simply stay drawn until they resume.
 */
Awful.measurePosts = function(posts) {
  var measuring = [];
  posts.forEach(function(post) {
    if (!post.hasAttribute('data-awful-measured')) {
      post.setAttribute('data-awful-measured', '');
      measuring.push(post);
    }
  });
  Awful.drawPostsBriefly(measuring);

  // These posts are laid out now, so settle which of their quotes collapse before the caller measures them (rather than in a later frame, which would change their heights after any scroll correction).
  measuring.forEach(function(post) {
    post.querySelectorAll(SELECTORS.QUOTES).forEach(Awful.checkQuoteCollapsible);
  });
};


/**
 Draws `posts` for two animation frames, long enough for WebKit to record their real heights. Drawing a post again while it's already drawn restarts its two frames.
 */
Awful.drawPostsBriefly = function(posts) {
  if (posts.length === 0) { return; }
  var token = Awful.drawPostsToken = (Awful.drawPostsToken || 0) + 1;
  posts.forEach(function(post) {
    post.classList.add('awful-measuring');
    post.awfulDrawToken = token;
  });
  // The height each post was drawn at. While a post is drawn, anything in it that loads lays out straight away, so a redraw in that window can't measure the post as it was from the document; this is what it was. See `Awful.redrawMeasuredPostsContaining`.
  posts.forEach(function(post) {
    post.awfulDrawnHeight = post.getBoundingClientRect().height;
  });

  requestAnimationFrame(function() {
    requestAnimationFrame(function() {
      posts.forEach(function(post) {
        if (post.awfulDrawToken === token) {
          post.classList.remove('awful-measuring');
        }
      });
    });
  });
};


/**
 Keeps measured posts' recorded heights up to date as their content arrives.

 A measured post is usually skipped again (it's offscreen) before its avatar, images and embeds finish loading, and a skipped post keeps the height WebKit recorded without them, so it would grow as the reader scrolls into it. Drawing it again whenever something in it loads or resizes (embeds resize their iframes through `style`) updates that height soon after the measuring, while the reader is most likely still. Posts never measured sit at their placeholder height until drawn anyway.

 A redrawn post that sits entirely above the viewport (posts put back by Previous Posts, or measured on the way to a quoted post further down) grows right there, which would shove everything the reader is looking at down the screen: WebKit's scroll anchoring doesn't compensate for it, and nothing else would. So the scroll position moves by however much those posts changed, and the reader's post stays put.
 */
Awful.redrawMeasuredPostsContaining = function(nodes) {
  var posts = new Set();
  nodes.forEach(function(node) {
    var element = node.nodeType === Node.ELEMENT_NODE ? node : node.parentElement;
    var post = element && element.closest(SELECTORS.POST_ELEMENTS);
    if (post && post.hasAttribute('data-awful-measured')) {
      posts.add(post);
    }
  });
  var redrawing = Array.from(posts);
  if (redrawing.length === 0) { return; }

  // Each post's height before whatever just loaded or resized. A skipped post is still at the height WebKit remembered, so its box says. A post still drawn from an earlier redraw (its second image arriving within two frames of its first) has already laid the new content out by now, so the height it was drawn at stands in.
  var before = redrawing.map(function(post) {
    var rect = post.getBoundingClientRect();
    var height = post.classList.contains('awful-measuring') && post.awfulDrawnHeight !== undefined ? post.awfulDrawnHeight : rect.height;
    return { top: rect.top, height: height };
  });
  Awful.drawPostsBriefly(redrawing);

  var growthAbove = 0;
  redrawing.forEach(function(post, i) {
    // Only posts wholly above the viewport; one straddling its top edge grows partly on screen, and there's no telling which side.
    if (before[i].top + before[i].height <= 0) {
      growthAbove += post.getBoundingClientRect().height - before[i].height;
    }
  });
  Awful.keepViewportSteady(growthAbove);
};

document.addEventListener('load', function(event) {
  if (event.target instanceof HTMLImageElement || event.target instanceof HTMLIFrameElement) {
    // Its size may change which of a collapsible quote's first lines are blank.
    for (var quote = event.target.closest('.bbc-block.collapsible'); quote; quote = quote.parentElement.closest('.bbc-block.collapsible')) {
      Awful.updateQuoteCollapsedLines(quote);
    }
    Awful.redrawMeasuredPostsContaining([event.target]);
  }
}, true);

new MutationObserver(function(mutations) {
  Awful.redrawMeasuredPostsContaining(mutations.map(function(m) { return m.target; }));
}).observe(document.body, { childList: true, subtree: true, attributes: true, attributeFilter: ['style', 'height', 'width', 'src'] });


/**
 Returns the web view frame of the post at (x, y) in web view coordinates.
 */
Awful.postElementAtPoint = function(x, y) {
    var elementAtPoint = document.elementFromPoint(x, y);
    var postElement = elementAtPoint && elementAtPoint.closest('post');
    return postElement ? Awful.frameOfElement(postElement) : null;
};


/**
 Returns the topmost-visible post's ID and the pixel offset of the viewport top above its top edge (positive = scrolled into the post). Used by scene state restoration.
 */
Awful.topVisiblePost = function() {
  var posts = document.querySelectorAll(SELECTORS.POST_ELEMENTS);
  for (var i = 0; i < posts.length; i++) {
    var post = posts[i];
    var rect = post.getBoundingClientRect();
    // Use bottom (not top) so a partially-scrolled-past post still anchors to itself.
    if (rect.bottom > 0 && post.id) {
      return { postID: post.id, deltaY: -rect.top };
    }
  }
  return null;
};


/**
 Turns all links with `data-awful-linkified-image` attributes into img elements.
 */
Awful.loadLinkifiedImages = function() {
  var links = document.querySelectorAll('[data-awful-linkified-image]');
  Array.prototype.forEach.call(links, function(link) {
    var url = link.textContent;
    var img = document.createElement('img');
    img.setAttribute('alt', "");
    img.setAttribute('border', '0');
    img.setAttribute('src', url);
    link.parentNode.replaceChild(img, link);
  });
};


/**
 Marks as read all posts up to and including the identified post.
 */
Awful.markReadUpToPostWithID = function(postID) {
  var lastReadPost = document.getElementById(postID);
  if (!lastReadPost) { return; }

  // Go backward, marking as seen.
  var currentPost = lastReadPost;
  while (currentPost) {
    currentPost.classList.add('seen');
    currentPost = currentPost.previousElementSibling;
  }

  // Go forward, marking as unseen.
  var currentPost = lastReadPost.nextElementSibling;
  while (currentPost) {
    currentPost.classList.remove('seen');
    currentPost = currentPost.nextElementSibling;
  }
};


/**
 Returns the index of the post that contains the element, if any. The element can be a `<post>` element or appear in any subtree of a `<post>` element.

 @param {Element} element - An element in the document.
 @returns {?number} The index of the post where `element` appears, where `0` is the first post in the document; or `null` if `element` is not in a `<post>` element.
 */
Awful.postIndexOfElement = function(element) {
  var post = element.closest('post');
  if (!post) {
    return null;
  }

  var i = 0;
  var curr = post.previousElementSibling;
  while (curr) {
    if (curr.nodeName === "POST") {
      i += 1;
    }
    curr = curr.previousElementSibling;
  }

  return i;
};


/**
 Adds some posts to the top of the #posts element.
 */
Awful.prependPosts = function(postsHTML) {
  var oldHeight = document.documentElement.scrollHeight;

  var container = document.getElementById('posts');
  var firstExisting = container.firstElementChild;
  container.insertAdjacentHTML('afterbegin', postsHTML);

  // The reader scrolls up into these next, so give them their real heights now, which also makes the scroll correction below exact.
  var inserted = [];
  for (var el = container.firstElementChild; el && el !== firstExisting; el = el.nextElementSibling) {
    if (el.matches(SELECTORS.POST_ELEMENTS)) {
      inserted.push(el);
    } else {
      inserted.push.apply(inserted, el.querySelectorAll(SELECTORS.POST_ELEMENTS));
    }
  }
  Awful.measurePosts(inserted);

  // An embed loading just above the reader mid-scroll shoves the page down, so rather than waiting for these to near the viewport, start their embeds now while the reader is still (and scroll anchoring can correct for them). The observers only exist when their embed setting is on.
  if (Awful.tweetLazyLoadObserver) {
    inserted.forEach(function(post) { Awful.embedTweetNow(post); });
  }
  if (Awful.blueskyLazyLoadObserver) {
    inserted.forEach(function(post) { Awful.embedBlueskyPostsNow(post); });
  }

  if (window.twttr) {
    window.twttr.ready(function() {
      Awful.embedTweets();
    });
  }

  var newHeight = document.documentElement.scrollHeight;
  window.scrollBy(0, newHeight - oldHeight);
};


/**
 Adds some posts to the bottom of a container element (endless scroll).

 @param {string} postsHTML - HTML for the new posts (and any page dividers).
 @param {string} [containerID] - ID of the container to append into. Defaults to 'posts'; the Leper's Colony passes 'punishments'.
 @param {string} [endHTML] - End-of-thread marker HTML, passed when the appended page is the last. Inserted at the end of the body (its usual spot), e.g. the spacer that keeps the frog below the last post.
 */
Awful.appendPosts = function(postsHTML, containerID, endHTML) {
  var container = document.getElementById(containerID || 'posts');
  if (!container) { return; }

  // Remove stale end-of-thread markers rendered when the initial page was believed to be the last; they'd otherwise sit below appended content.
  ['end', 'endf'].forEach(function(id) {
    var el = document.getElementById(id);
    if (el) { el.remove(); }
  });

  var lastExisting = container.lastElementChild;
  container.insertAdjacentHTML('beforeend', postsHTML);

  if (endHTML) {
    document.body.insertAdjacentHTML('beforeend', endHTML);
  }

  // Scope the follow-up work to the newly inserted elements. Re-running the
  // global setup here tears down and re-observes every post in the thread (and
  // re-arms every image timer) on each append — O(posts) work, growing with the
  // thread, and it lands right while the user is scrolling toward the bottom.
  var newElements = [];
  for (var el = lastExisting ? lastExisting.nextElementSibling : container.firstElementChild; el; el = el.nextElementSibling) {
    newElements.push(el);
  }
  Awful.observeCollapsibleQuotes(newElements);

  if (Awful.tweetLazyLoadObserver || Awful.ghostLottieObserver) {
    newElements.forEach(function(node) {
      var posts = (node.matches && node.matches(SELECTORS.POST_ELEMENTS))
        ? [node]
        : Array.from(node.querySelectorAll ? node.querySelectorAll(SELECTORS.POST_ELEMENTS) : []);
      posts.forEach(function(post) {
        if (Awful.tweetLazyLoadObserver) { Awful.tweetLazyLoadObserver.observe(post); }
        if (Awful.ghostLottieObserver) { Awful.ghostLottieObserver.observe(post); }
      });
    });
    Awful.monitorAppendedContentImages(newElements);
  } else if (window.twttr) {
    // Appending before the initial tweet setup ran; fall back to the full setup.
    window.twttr.ready(function() {
      Awful.embedTweets();
    });
    Awful.applyTimeoutToLoadingImages();
  } else {
    Awful.monitorAppendedContentImages(newElements);
  }

  Awful.setupRetryHandler();
};


/**
 Replaces the announcement HTML.

 @param {string} html - The updated HTML for the announcement.
 */
Awful.setAnnouncementHTML = function(html) {
  var post = document.querySelector('post');
  if (post) {
    post.remove();
  }

  document.body.insertAdjacentHTML('beforeend', html);
  Awful.observeCollapsibleQuotes([document]);
};


Awful.deadTweetBadgeHTML = function(url, tweetID){
    // Sanitize URL to prevent XSS attacks
    const safeURL = Awful.sanitizeURL(url);

    // get twitter username from url (with fallback for malformed URLs)
    let tweeter = 'unknown';
    try {
        const match = url.match(/(?:https?:\/\/)?(?:www\.)?twitter\.com\/(?:#!\/)?@?([^\/\?\s]*)/);
        if (match && match[1]) {
            tweeter = Awful.escapeHTML(match[1]);
        }
    } catch (e) {
        console.error('Error parsing tweet URL:', e);
    }

    // Escape tweetID for use in HTML attributes
    const safeTweetID = Awful.escapeHTML(tweetID);

    var html =
    `<div class="ghost-lottie">
            <lottie-player id="left-ghost-${safeTweetID}" class="left-ghost-${safeTweetID}" background="transparent" speed="1" loop autoplay>
            </lottie-player>
     </div>
    <span class="dead-tweet-title">DEAD TWEET</span>
    <a class="dead-tweet-link" href="${safeURL}">@${tweeter}</a>
    <a class="dead-embed-retry" data-retry-tweet="${safeTweetID}" data-tweet-url="${safeURL}" href="#">Retry</a>
    `;

    return html;
};

// Dead Image Badge (similar to dead tweet). The ghost animation is optional
// (Frog & Ghost setting); the badge itself always renders so a failed image is
// never invisible.
Awful.deadImageBadgeHTML = function(url, imageID, includeGhost) {
    const safeURL = Awful.sanitizeURL(url);

    let filename = 'unknown';
    try {
        const urlParts = url.split('/').pop().split('?')[0];
        if (urlParts) {
            filename = Awful.escapeHTML(urlParts);
        }
    } catch (e) {
        console.error('Error parsing image URL:', e);
    }

    const safeImageID = Awful.escapeHTML(imageID);

    const ghostHTML = includeGhost ?
    `<div class="ghost-lottie">
            <lottie-player id="image-ghost-${safeImageID}" class="image-ghost-${safeImageID}" background="transparent" speed="1" loop autoplay>
            </lottie-player>
     </div>
    ` : '';

    var html =
    `${ghostHTML}<span class="dead-embed-title">DEAD IMAGE</span>
    <a class="dead-embed-link" href="${safeURL}">${filename}</a>
    <a class="dead-embed-retry" data-retry-image="${safeURL}" href="#">Retry</a>
    `;

    return html;
};


/**
 Sets the "dark" class on the `<body>` element.

 @param {boolean} `true` for dark mode, `false` for light mode.
 */
Awful.setDarkMode = function(dark) {
  document.body.classList.toggle('dark', dark);
};


/**
 Shows or hides the light blur under the status bar (`#awful-status-bar-blur` in the posts view stylesheet), adding it to the page if needed.

 @param {boolean} visible - `true` to fade the blur in, `false` to fade it out.
 @param {number} top - Where the blur starts, in CSS pixels from the top of the viewport that fixed elements are placed in. Negative to reach above it.
 @param {number} height - The blur's height in CSS pixels.
 */
Awful.setStatusBarBlur = function(visible, top, height) {
  var blur = document.getElementById('awful-status-bar-blur');
  if (!blur) {
    blur = document.createElement('div');
    blur.id = 'awful-status-bar-blur';
    blur.setAttribute('aria-hidden', 'true');
    document.body.appendChild(blur);
  }
  blur.style.setProperty('--awful-status-bar-blur-top', top + 'px');
  blur.style.setProperty('--awful-status-bar-blur-height', height + 'px');
  blur.classList.toggle('visible', visible);
};


/**
 Updates the externally-updatable stylesheet, which lets us make changes quickly without going through a full app update.
 */
Awful.setExternalStylesheet = function(stylesheet) {
  var externalStyle = document.getElementById('awful-external-style');
  if (externalStyle) {
    externalStyle.innerText = stylesheet;
  }
};


/**
 Updates the stylesheet for custom platinum icons, which is made from the Forums' own stylesheet.
 */
Awful.setPlatinumIconStylesheet = function(stylesheet) {
  var style = document.getElementById('awful-platinum-icons');
  if (style) {
    style.textContent = stylesheet;
  }
};


/**
 Updates the user-specified font scale setting.

 @param {number} percentage - The user's selected font scale as a percentage.
 */
Awful.setFontScale = function(percentage) {
  var style = document.getElementById('awful-font-scale-style');
  if (!style) {
    return;
  }

  if (percentage == 100) {
    style.textContent = '';
  } else {
    style.textContent = ".nameanddate, .postbody, footer { font-size: " + percentage + "%; }";
  }
};


/**
 Updates the user-specified setting to highlight the logged-in user's username whenever it occurs in posts.

 @param {boolean} highlightMentions - `true` to highlight the logged-in user's username, `false` to remove any such highlighting.
 */
Awful.setHighlightMentions = function(highlightMentions) {
  var mentions = document.querySelectorAll(".postbody span.mention");
  Array.prototype.forEach.call(mentions, function(mention) {
    mention.classList.toggle("highlight", highlightMentions);
  });
};


/**
 Updates the user-specified setting to highlight quote blocks that cite the logged-in user.

 @param {boolean} highlightQuotes - `true` to highlight quotes written by the user, `false` to remove any such highlighting.
 */
Awful.setHighlightQuotes = function(highlightQuotes) {
  var quotes = document.querySelectorAll(".bbc-block.mention");
  Array.prototype.forEach.call(quotes, function(quote) {
    quote.classList.toggle("highlight", highlightQuotes);
  });
};


/**
 Replaces a particular post's innerHTML.
 */
Awful.setPostHTMLAtIndex = function(postHTML, i) {
  // nth-of-type is 1-indexed, but the app uses 0-indexing.
  var post = document.querySelector(`post:nth-of-type(${i + 1})`);
  post.outerHTML = postHTML;
  Awful.observeCollapsibleQuotes([document.querySelector(`post:nth-of-type(${i + 1})`)]);
};


/**
 Watches the posts in `roots` (elements or documents) that have quotes, so that as each nears the viewport its long quotes get a toggle to collapse them (see `Awful.checkQuoteCollapsible`).

 Posts use `content-visibility: auto`, so a quote can only be measured once its post is laid out. Each post is measured (see `Awful.measurePosts`, which settles its quotes) as it comes within lookahead distance, so a quote that starts collapsed is collapsed before it's on screen.

 Not torn down by `Awful.cleanupObservers`, which `Awful.embedTweets` calls to reset the tweet observers.
 */
Awful.observeCollapsibleQuotes = function(roots) {
  if (!Awful.quotePostObserver) {
    Awful.quotePostObserver = new IntersectionObserver(function(entries) {
      var posts = [];
      entries.forEach(function(entry) {
        if (entry.isIntersecting) {
          Awful.quotePostObserver.unobserve(entry.target);
          posts.push(entry.target);
        }
      });
      Awful.measurePosts(posts);
    }, {
      rootMargin: `${LAZY_LOAD_LOOKAHEAD_DISTANCE} 0px`,
      threshold: INTERSECTION_THRESHOLD_MIN
    });
  }

  Array.prototype.forEach.call(roots, function(root) {
    if (!root) { return; }
    var posts = (root.matches && root.matches(SELECTORS.POST_ELEMENTS)) ? [root] : root.querySelectorAll(SELECTORS.POST_ELEMENTS);
    Array.prototype.forEach.call(posts, function(post) {
      // A measured post had its quotes settled then.
      if (!post.hasAttribute('data-awful-measured') && post.querySelector(SELECTORS.QUOTES)) {
        Awful.quotePostObserver.observe(post);
      }
    });
  });
};


/**
 Gives the quote containing `blockquote` an arrow in its header to collapse or expand it if it's longer than `QUOTE_COLLAPSED_LINES` lines or contains an embed, collapsing it when the user wants long quotes collapsed.

 An embed counts whether or not it has loaded (an image that hasn't loaded yet takes no space, so the quote would otherwise measure short), so this is also called when a tweet or Bluesky post is embedded into a quote. Measuring the quote's length needs its post laid out.
 */
Awful.checkQuoteCollapsible = function(blockquote) {
  var quote = blockquote.parentElement;
  if (quote.classList.contains('collapsible')) {
    // Something new in the quote (e.g. an embed) may change which of its first lines are blank.
    Awful.updateQuoteCollapsedLines(quote);
    return;
  }
  var header = quote.querySelector(':scope > h4');
  if (!header) { return; }
  var lineHeight = Awful.lineHeightOf(blockquote);
  if (!blockquote.querySelector(SELECTORS.QUOTE_EMBEDS)) {
    // Half a line of slack so rounding doesn't make a quote of exactly that many lines collapsible.
    var maxHeight = (QUOTE_COLLAPSED_LINES + 0.5) * lineHeight;
    if (blockquote.scrollHeight <= maxHeight) { return; }
  }

  quote.classList.add('collapsible');
  Awful.updateQuoteCollapsedLines(quote, lineHeight);

  // Added after `updateQuoteCollapsedLines` forces a style update, so the arrow's first rotation is its starting one and it doesn't spin as the page loads.
  var toggle = document.createElement('button');
  toggle.type = 'button';
  toggle.className = 'quote-collapse-toggle';
  var arrow = document.createElement('img');
  arrow.src = 'awful-resource://quote-collapse-arrow.png';
  arrow.alt = '';
  toggle.appendChild(arrow);
  // First in the header so it floats to the right of the header's first line.
  header.insertBefore(toggle, header.firstChild);

  Awful.setQuoteCollapsed(quote, document.body.classList.contains('collapse-long-quotes'), false);
};


/**
 Sets how many lines a collapsible quote shows when collapsed: up to `QUOTE_COLLAPSED_LINES`, ending on the last of those with something on it. A collapsed quote whose last line is blank (say, a paragraph break before an image) looks complete rather than cut off.

 Works whether the quote is collapsed or not, as clipping doesn't move what's in it. Its post must be laid out.

 @param {Element} quote - A `.bbc-block.collapsible` element.
 @param {number} [lineHeight] - The quote's line height, if already known.
 */
Awful.updateQuoteCollapsedLines = function(quote, lineHeight) {
  var blockquote = quote.querySelector(':scope > blockquote');
  lineHeight = lineHeight || Awful.lineHeightOf(blockquote);
  var top = blockquote.getBoundingClientRect().top + parseFloat(getComputedStyle(blockquote).paddingTop);
  var limit = top + QUOTE_COLLAPSED_LINES * lineHeight;

  // The bottom of the lowest text or image starting within the lines that could show.
  var bottom = top;
  var consider = function(rect) {
    if (rect.height > 0 && rect.top < limit) { bottom = Math.max(bottom, rect.bottom); }
  };
  var walker = document.createTreeWalker(blockquote, NodeFilter.SHOW_TEXT);
  var range = document.createRange();
  for (var text = walker.nextNode(); text; text = walker.nextNode()) {
    if (!/\S/.test(text.data)) { continue; }
    range.selectNodeContents(text);
    var rects = range.getClientRects();
    // Text comes in reading order, so once a line starts below the limit, so does the rest.
    if (rects.length > 0 && rects[0].top >= limit) { break; }
    Array.prototype.forEach.call(rects, consider);
  }
  blockquote.querySelectorAll('img, video, iframe').forEach(function(media) {
    consider(media.getBoundingClientRect());
  });

  // A line counts when anything on it reaches below its top (less a pixel for rounding). Nothing laid out yet (e.g. images still loading) gets every line; it's counted again as images load.
  var lines = bottom > top ? Math.ceil((bottom - top - 1) / lineHeight) : QUOTE_COLLAPSED_LINES;
  lines = Math.min(QUOTE_COLLAPSED_LINES, Math.max(1, lines));
  quote.style.setProperty('--awful-quote-lines', lines);
};


/**
 Checks whether each quote containing `element` is now collapsible (see `Awful.checkQuoteCollapsible`), e.g. after an embed was put in it.
 */
Awful.checkQuotesContaining = function(element) {
  for (var blockquote = element.parentElement && element.parentElement.closest(SELECTORS.QUOTES);
       blockquote;
       blockquote = blockquote.parentElement.closest(SELECTORS.QUOTES)) {
    Awful.checkQuoteCollapsible(blockquote);
  }
};


/**
 Returns the height in CSS pixels of a line of text in `element`, which must be laid out.
 */
Awful.lineHeightOf = function(element) {
  // The `lh` unit (iOS 16.4+) is exact, even for `line-height: normal`.
  if (CSS.supports('height', '1lh')) {
    var probe = document.createElement('div');
    probe.style.height = '1lh';
    element.appendChild(probe);
    var height = probe.offsetHeight;
    probe.remove();
    if (height > 0) { return height; }
  }
  var style = getComputedStyle(element);
  var lineHeight = parseFloat(style.lineHeight);
  return isNaN(lineHeight) ? parseFloat(style.fontSize) * 1.2 : lineHeight;
};


/**
 Collapses or expands a collapsible quote.

 @param {Element} quote - A `.bbc-block.collapsible` element.
 @param {boolean} collapsed - `true` to collapse the quote, `false` to expand it.
 @param {boolean} byUser - `true` when the user tapped to do this, so changing the "collapse long quotes" setting leaves this quote alone. Only changes the user makes animate the quote's height.
 */
Awful.setQuoteCollapsed = function(quote, collapsed, byUser) {
  if (byUser) {
    quote.setAttribute('data-awful-user-toggled', '');
  }

  var toggle = quote.querySelector(':scope > h4 > .quote-collapse-toggle');
  toggle.setAttribute('aria-expanded', collapsed ? 'false' : 'true');
  toggle.setAttribute('aria-label', collapsed ? 'Expand quote' : 'Collapse quote');

  if (quote.classList.contains('collapsed') === collapsed) { return; }
  if (byUser && !window.matchMedia('(prefers-reduced-motion: reduce)').matches) {
    Awful.animateQuoteCollapsed(quote, collapsed);
  } else {
    if (quote.awfulFinishAnimation) { quote.awfulFinishAnimation(); }
    quote.classList.toggle('collapsed', collapsed);
    Awful.redrawMeasuredPostsContaining([quote]);
  }
};


/**
 Animates a collapsible quote's body to its collapsed or expanded height.
 */
Awful.animateQuoteCollapsed = function(quote, collapsed) {
  var blockquote = quote.querySelector(':scope > blockquote');

  // Start from wherever the body is now, which may be partway through an earlier animation.
  var fromHeight = blockquote.getBoundingClientRect().height;
  if (quote.awfulFinishAnimation) { quote.awfulFinishAnimation(); }

  quote.classList.toggle('collapsed', collapsed);
  var toHeight = blockquote.getBoundingClientRect().height;

  blockquote.style.overflow = 'hidden';
  // WebKit shudders a masked body's text by a point as its height changes, so a collapsing quote's fade waits until it settles.
  blockquote.style.setProperty('-webkit-mask-image', 'none');
  blockquote.style.maxHeight = `${fromHeight}px`;
  blockquote.offsetHeight; // Forces layout at `fromHeight`, so the change below transitions.
  blockquote.style.transition = `max-height ${QUOTE_COLLAPSE_DURATION_MS}ms ease-in-out`;
  blockquote.style.maxHeight = `${toHeight}px`;

  var finish = function() {
    clearTimeout(timeout);
    blockquote.removeEventListener('transitionend', onTransitionEnd);
    blockquote.style.removeProperty('transition');
    blockquote.style.removeProperty('max-height');
    blockquote.style.removeProperty('overflow');
    blockquote.style.removeProperty('-webkit-mask-image');
    delete quote.awfulFinishAnimation;
    Awful.redrawMeasuredPostsContaining([quote]);
  };
  var onTransitionEnd = function(event) {
    if (event.target === blockquote && event.propertyName === 'max-height') { finish(); }
  };
  blockquote.addEventListener('transitionend', onTransitionEnd);
  // In case the transition never runs (e.g. the heights were equal).
  var timeout = setTimeout(finish, QUOTE_COLLAPSE_DURATION_MS + 100);
  quote.awfulFinishAnimation = finish;
};


/**
 Updates the user-specified setting to collapse long quotes. Quotes the user has collapsed or expanded themselves are left as they are.

 @param {boolean} collapseLongQuotes - `true` to collapse long quotes, `false` to expand them.
 */
Awful.setCollapseLongQuotes = function(collapseLongQuotes) {
  document.body.classList.toggle('collapse-long-quotes', collapseLongQuotes);
  document.querySelectorAll('.bbc-block.collapsible:not([data-awful-user-toggled])').forEach(function(quote) {
    Awful.setQuoteCollapsed(quote, collapseLongQuotes, false);
  });
};


/**
 Whether animations are currently frozen because the app's window is inactive. See `Awful.setAnimationsPaused`.
 */
Awful.animationsPaused = false;

/**
 Whether an image is (probably) an animated GIF: its URL's path ends in `.gif`. There's no DOM API for asking whether an image animates, so this is the heuristic. Tap-to-play GIFs count once playing, since their `src` is then the GIF; while posterized their `src` is a still image and they're left alone.

 @param {HTMLImageElement} img
 */
Awful.isGIFImage = function(img) {
  var src = img.currentSrc || img.src;
  if (!src) { return false; }
  if (/^data:image\/gif[;,]/i.test(src)) { return true; }
  try {
    return /\.gif$/i.test(new URL(src, document.baseURI).pathname);
  } catch (error) {
    return false;
  }
};

/**
 Layout and paint properties copied from a frozen image onto its stand-in canvas. Stylesheet rules that select on the element type (`img`, `.customTitle img:first-child`) can't match a canvas, so the image's computed values go on as inline styles instead.
 */
Awful.frozenGIFCopiedStyles = [
  'display', 'vertical-align', 'float', 'clear', 'box-sizing',
  'margin-top', 'margin-right', 'margin-bottom', 'margin-left',
  'padding-top', 'padding-right', 'padding-bottom', 'padding-left',
  'border-top-width', 'border-right-width', 'border-bottom-width', 'border-left-width',
  'border-top-style', 'border-right-style', 'border-bottom-style', 'border-left-style',
  'border-top-color', 'border-right-color', 'border-bottom-color', 'border-left-color',
  'border-top-left-radius', 'border-top-right-radius', 'border-bottom-right-radius', 'border-bottom-left-radius',
  'position', 'top', 'right', 'bottom', 'left', 'z-index',
  'grid-row-start', 'grid-row-end', 'grid-column-start', 'grid-column-end', 'align-self', 'justify-self', 'order',
  'flex-grow', 'flex-shrink', 'flex-basis',
  'transform', 'transform-origin', 'opacity', 'box-shadow', 'object-fit', 'object-position', 'visibility'
];

/**
 Replaces a loaded GIF with a canvas, so it stops animating (and WebKit stops decoding it). The canvas copies the image's classes, its computed layout styles and its layout box's size, so layout and styling don't change. Does nothing for an image that isn't a loaded GIF or is already frozen.

 `drawImage` only ever draws an animated image's first frame, so that's what the canvas shows. The native side covers the web view with a snapshot taken just before freezing, so the reader sees the frame each GIF was on instead.

 @param {HTMLImageElement} img
 */
Awful.freezeGIF = function(img) {
  if (img.dataset.awfulFrozen || !img.complete || img.naturalWidth === 0 || !Awful.isGIFImage(img)) { return; }
  if (img.offsetWidth === 0 || img.offsetHeight === 0) { return; }

  var canvas = document.createElement('canvas');
  canvas.width = img.naturalWidth;
  canvas.height = img.naturalHeight;
  canvas.className = img.className;
  canvas.classList.add('awful-frozen-gif');
  var computed = getComputedStyle(img);
  Awful.frozenGIFCopiedStyles.forEach(function(property) {
    canvas.style.setProperty(property, computed.getPropertyValue(property));
  });
  // The computed size, not getBoundingClientRect or offsetWidth: a transformed ancestor (custom titles are scaled down) scales the canvas too, so the already-scaled rect would shrink it twice, and offsetWidth rounds to whole pixels, which a scaled fraction then rounds differently. The computed value is the fractional layout size in the box-sizing copied above.
  canvas.style.width = computed.getPropertyValue('width');
  canvas.style.height = computed.getPropertyValue('height');
  try {
    canvas.getContext('2d').drawImage(img, 0, 0);
  } catch (error) {
    return;
  }
  img.insertAdjacentElement('afterend', canvas);
  img.dataset.awfulFrozen = '1';
  img.dataset.awfulFrozenDisplay = img.style.display;
  img.style.display = 'none';
};

/**
 Undoes `Awful.freezeGIF`. WebKit doesn't advance a hidden GIF, so it carries on from the frame it was on when frozen.

 @param {HTMLImageElement} img
 */
Awful.thawGIF = function(img) {
  if (!img.dataset.awfulFrozen) { return; }
  var canvas = img.nextElementSibling;
  if (canvas && canvas.classList.contains('awful-frozen-gif')) {
    canvas.remove();
  }
  img.style.display = img.dataset.awfulFrozenDisplay || '';
  delete img.dataset.awfulFrozenDisplay;
  delete img.dataset.awfulFrozen;
};

/**
 Pauses a video or Lottie player and marks it, so `Awful.resumeAfterInactive` knows to start it again. Callers check `Awful.isPlaying` first, so a player the user paused themselves stays paused on resume.

 @param {HTMLMediaElement|Element} player
 */
Awful.pauseWhileInactive = function(player) {
  player.dataset.awfulPausedForInactive = '1';
  player.pause();
};

/**
 Starts a video or Lottie player again if `Awful.pauseWhileInactive` paused it.

 @param {HTMLMediaElement|Element} player
 */
Awful.resumeAfterInactive = function(player) {
  if (!player.dataset.awfulPausedForInactive) { return; }
  delete player.dataset.awfulPausedForInactive;
  var playing = player.play();
  // A video's play() returns a promise that rejects when autoplay isn't allowed. That's fine, the user can tap it.
  if (playing && playing.catch) { playing.catch(function() {}); }
};

/**
 Whether a video or Lottie player is playing right now.

 @param {HTMLMediaElement|Element} player
 */
Awful.isPlaying = function(player) {
  if (player instanceof HTMLMediaElement) {
    return !player.paused && !player.ended;
  }
  return player.currentState === 'playing';
};

/**
 Freezes (when `true`) or resumes (when `false`) everything that moves on its own: GIFs (avatars included), videos, and Lottie players. The native side calls this as the app becomes inactive and active. Idempotent, and remembered so GIFs that finish loading and players that start while paused are frozen too.

 @param {boolean} paused
 @returns {number} How many GIFs are frozen afterwards, for the native side's log.
 */
Awful.setAnimationsPaused = function(paused) {
  Awful.animationsPaused = !!paused;

  Array.prototype.forEach.call(document.querySelectorAll('img'), function(img) {
    if (paused) {
      Awful.freezeGIF(img);
    } else {
      Awful.thawGIF(img);
    }
  });

  var players = document.querySelectorAll('video, ' + SELECTORS.LOTTIE_PLAYERS);
  Array.prototype.forEach.call(players, function(player) {
    if (typeof player.play !== 'function' || typeof player.pause !== 'function') { return; }
    if (paused) {
      if (Awful.isPlaying(player)) { Awful.pauseWhileInactive(player); }
    } else {
      Awful.resumeAfterInactive(player);
    }
  });

  return document.querySelectorAll('canvas.awful-frozen-gif').length;
};

// A GIF that finishes loading while paused (lazy images below the fold, avatars shown via setShowAvatars) freezes right away.
document.addEventListener('load', function(event) {
  if (Awful.animationsPaused && event.target instanceof HTMLImageElement) {
    Awful.freezeGIF(event.target);
  }
}, true);

// A video or Lottie player that starts while paused (autoplay on a late embed, a ghost player created by embedTweets) pauses right away and resumes with the rest. Neither element's play event bubbles, hence the capture phase.
document.addEventListener('play', function(event) {
  var target = event.target;
  if (Awful.animationsPaused && target instanceof Element && target.matches('video, ' + SELECTORS.LOTTIE_PLAYERS)) {
    Awful.pauseWhileInactive(target);
  }
}, true);


/**
 Updates the user-specified setting to show avatars.

 @param {boolean} showAvatars - `true` to show user avatars, `false` to hide user avatars.
 */
Awful.setShowAvatars = function(showAvatars) {
  if (showAvatars) {
    var headers = document.querySelectorAll('header[data-awful-avatar]');
    Array.prototype.forEach.call(headers, function(header) {
      var img = document.createElement('img');
      img.classList.add("avatar");
      img.setAttribute('alt', "");
      img.setAttribute('src', header.dataset.awfulAvatar);
      header.insertBefore(img, header.firstChild);

      header.removeAttribute('data-awful-avatar');

      var post = header.closest('post');
      if (post) {
        post.classList.remove("no-avatar");
      }
    });
  } else {
    var imgs = document.querySelectorAll('header img.avatar');
    Array.prototype.forEach.call(imgs, function(img) {
      Awful.thawGIF(img);
      var header = img.closest('header');
      if (header) {
        header.dataset.awfulAvatar = img.getAttribute('src');
      }

      var post = img.closest('post');
      if (post) {
        post.classList.add("no-avatar");
      }

      img.remove();
    });
      
    // hide custom titles, which replace avatars when enabled on ipad
    var customTitles = document.querySelectorAll('.customTitle');

    Array.prototype.forEach.call(customTitles, function(customTitle) {
        if (customTitle.classList.contains('hidden')) {
            customTitle.classList.remove('hidden')
        } else {
            customTitle.classList.add('hidden')
        }
    });
  }
};


/**
 Toggles aria-hidden on post metadata so iOS Spoken Content / VoiceOver skips usernames, regdates, and post dates.

 @param {boolean} hide - `true` to mark the post header and post date as aria-hidden, `false` to restore them.
 */
Awful.setHidePostMetadataForReader = function(hide) {
  var els = document.querySelectorAll('post > header, post > footer');
  Array.prototype.forEach.call(els, function(el) {
    if (hide) {
      el.setAttribute('aria-hidden', 'true');
    } else {
      el.removeAttribute('aria-hidden');
    }
  });
};


/**
 Updates the stylesheet for the currently-selected theme.

 @param {string} css - The replacement stylesheet from the new theme.
 */
Awful.setThemeStylesheet = function(css) {
  var style = document.getElementById('awful-inline-style');
  if (!style) { return; }
  style.textContent = css;
};


document.body.addEventListener('click', Awful.handleClickEvent);

// Right-click (the Mac, or a pointer on iPad) asks the native side for the same menu a long press shows. Only over an image, link or video though, so the system's text menu still works elsewhere.
document.addEventListener('contextmenu', function(event) {
  var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.didRequestContextMenu;
  if (!handler) { return; }
  var interesting = Awful.interestingElementsAtPoint(event.clientX, event.clientY);
  if (interesting.spoiledImageURL || interesting.spoiledLink || interesting.spoiledVideo) {
    event.preventDefault();
    handler.postMessage({ "x": event.clientX, "y": event.clientY });
  }
});


// Listen for taps on the profile screen's rows.
var contact = document.getElementById('contact');
if (contact) {
  contact.addEventListener('click', function(event) {
    var row = event.target.closest('tr');
    if (!row) { return; }
    var service = row.querySelector('th');
    if (!service) { return; }

    if (service.textContent === "Private Message") {
      webkit.messageHandlers.sendPrivateMessage.postMessage({});
      event.preventDefault();
    } else if (service.textContent === "Homepage") {
      var td = row.querySelector('td');
      if (!td) { return; }
      var url = td.textContent;
      webkit.messageHandlers.showHomepageActions.postMessage({
        frame: Awful.frameOfElement(row),
        url: url
      });
      event.preventDefault();
    }
  });
}

var profileActions = document.getElementById('actions');
if (profileActions) {
  profileActions.addEventListener('click', function(event) {
    var button = event.target.closest('[data-action]');
    if (!button) { return; }

    if (button.dataset.action === "postHistory") {
      webkit.messageHandlers.showPostHistory.postMessage({});
      event.preventDefault();
    } else if (button.dataset.action === "rapSheet") {
      webkit.messageHandlers.showRapSheet.postMessage({});
      event.preventDefault();
    }
  });
  // Without a touch listener, iOS WebKit never applies :active, so the buttons wouldn't highlight when pressed.
  profileActions.addEventListener('touchstart', function() {}, { passive: true });
}


if (document.body.classList.contains('forum-26')) {
  Awful.fyadFlag.startFetching();
}

Awful.embedGfycat = function() {
  var postLinks = document.querySelectorAll('section.postbody a')

  Array.prototype.forEach.call(postLinks, function(link) {
    var vidInfo = matchVidLinkurl(link);
    if (vidInfo && isGfycatLink(link)) {
      var gifyKey = link.pathname.match(/([A-Za-z]+)(?:\/*)?/i);
      if (gifyKey) {
          fetch(`https://api.gfycat.com/v1/gfycats/${gifyKey[1]}`)
            .then(function(res) { res.json() })
            .then(function(l) {
              if (l.gfyItem) {
                  var div = document.createElement('div');
                  div.className = 'gifv_video';
                  div.innerHTML = gfyUrlToVideo(l.gfyItem.posterUrl, l.gfyItem.mp4Url);
                  link.replaceWith(div);
              }
            })
            .catch(console.warn); //ignore errors, keep processing
      }
    }
  });

  function matchVidLinkurl(link) {
    var match = link.pathname.match(/(\.gifv|\.webm|\.mp4)$/i);
    if (!match)
        return null;
    return {
        extension: match[1]
    };
  }
  function isGfycatLink(link) {
    return /gfycat.com$/i.test(link.hostname);
  }
  function gfyUrlToVideo(posterUrl, mp4Url) {
      return `<video width="320" playsinline webkit-playsinline preload="metadata" controls loop muted="true" poster="${posterUrl}"><source src="${mp4Url}" type="video/mp4"></video>`;
  }
}

Awful.embedGfycat();

// Tell the native side whenever text selection starts or ends, so it can avoid stealing selection-drag gestures (e.g. the iPad swipe-to-reveal-sidebar pan).
(function() {
  var hadSelection = false;
  document.addEventListener('selectionchange', function() {
    var selection = document.getSelection();
    var hasSelection = !!selection && selection.type === 'Range';
    if (hasSelection !== hadSelection) {
      hadSelection = hasSelection;
      window.webkit.messageHandlers.textSelectionChanged.postMessage({ hasSelection });
    }
  });
})();

// Set up image loading if DOM is ready (DOMContentLoaded may have already fired)
// The early user script in RenderView.swift tracks when DOMContentLoaded fires
if (Awful.domContentLoadedFired) {
    if (typeof Awful.applyTimeoutToLoadingImages === 'function') {
        Awful.applyTimeoutToLoadingImages();
        Awful.setupRetryHandler();
        Awful.setupLazyImageErrorHandling();
    }
} else {
    document.addEventListener('DOMContentLoaded', function() {
        if (typeof Awful.applyTimeoutToLoadingImages === 'function') {
            Awful.applyTimeoutToLoadingImages();
            Awful.setupRetryHandler();
            Awful.setupLazyImageErrorHandling();
        }
    });
}

Awful.observeCollapsibleQuotes([document]);

// THIS SHOULD STAY AT THE BOTTOM OF THE FILE!
// All done; tell the native side we're ready.
window.webkit.messageHandlers.didRender.postMessage({});

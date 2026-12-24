//
//  Copyright 2025 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

// Catch JS errors to log them in the app.

import { TextQuoteAnchor } from "./vendor/hypothesis/anchoring/types";
import { getCurrentSelection } from "./selection";

window.addEventListener(
  "error",
  function (event) {
    webkit.messageHandlers.logError.postMessage({
      message: event.message,
      filename: event.filename,
      line: event.lineno,
    });
  },
  false
);

// Lays out what depends on the size of the page, each time it changes. Observers are called
// between the layout and the drawing of a page, so that another one never shows.
window.addEventListener(
  "load",
  function () {
    if (!readium.isReflowable) {
      return;
    }
    const observer = new ResizeObserver(() => {
      settleLayout();
      rememberSettledPosition();
      notifyProgressionsOnNextFrame();
    });
    observer.observe(document.body);

    // There's no use in laying out the text before `layOut()` does it with the right fonts.
    if (document.fonts.status === "loading") {
      document.body.style.setProperty(
        "content-visibility",
        "hidden",
        "important"
      );
    }
  },
  false
);

/**
 * The frame which will settle the layout after a change to the settings.
 */
var settlingFrame;

/**
 * Settles the layout before the next frame is drawn.
 *
 * New margins often come with a new size of the window, and a chapter takes a while to lay out.
 * By then both are here and need only one layout.
 */
function settleLayoutInNextFrame() {
  if (!settlingFrame) {
    settlingFrame = window.requestAnimationFrame(settleLayout);
    // Frames stop while the page is out of view.
    setTimeout(settlePendingLayout, 100);
  }
}

/**
 * Settles the layout now if it's about to be. To be called before using the current offset.
 */
export function settlePendingLayout() {
  if (settlingFrame) {
    settleLayout();
  }
}

/**
 * Puts the current page back in place in a resource which was laid out differently.
 */
function settleLayout() {
  window.cancelAnimationFrame(settlingFrame);
  settlingFrame = undefined;
  evenOutColumns();
  restorePosition();
}

function wait(milliseconds) {
  return new Promise((resolve) => setTimeout(resolve, milliseconds));
}

/**
 * Asks for the fonts of the text as soon as its styles are here.
 *
 * WebKit would only ask for them while laying out the text, and lay all of it out again once they
 * are here.
 */
function requestFonts() {
  const fonts = new Set();
  for (const element of document.querySelectorAll("body, body *")) {
    const { fontStyle, fontWeight, fontFamily } =
      window.getComputedStyle(element);
    fonts.add(`${fontStyle} ${fontWeight} 1em ${fontFamily}`);
  }
  for (const font of fonts) {
    // A font which can't be loaded leaves the text in another one.
    document.fonts.load(font).catch(() => {});
  }
}

var hasRequestedFonts = false;

function requestFontsOnceStyled() {
  const links = document.querySelectorAll('link[rel~="stylesheet"]');
  if (!hasRequestedFonts && Array.from(links).every((link) => link.sheet)) {
    hasRequestedFonts = true;
    requestFonts();
  }
}

document.addEventListener("DOMContentLoaded", function () {
  if (readium.isReflowable) {
    requestFontsOnceStyled();
    // The event of each stylesheet, which doesn't bubble.
    document.addEventListener("load", requestFontsOnceStyled, true);
  }
});

/**
 * Lays out the resource with its fonts, after which a location is where it will stay.
 */
export async function layOut() {
  // A font that never arrives only leaves the text in another one.
  const deadline = wait(1000);
  await loadedFonts(deadline);
  document.body.style.removeProperty("content-visibility");
  // Reading a size lays out the page, which makes it ask for any font missed so far.
  document.scrollingElement.scrollWidth;
  await loadedFonts(deadline);
  evenOutColumns();
}

async function loadedFonts(deadline) {
  if (document.fonts.status === "loading") {
    await Promise.race([document.fonts.ready, deadline]);
  }
}

/**
 * Waits for the page to be drawn as it is now.
 */
export async function drawn() {
  const twoFrames = new Promise((resolve) =>
    window.requestAnimationFrame(() => window.requestAnimationFrame(resolve))
  );
  // Frames stop while the page is out of view.
  await Promise.race([twoFrames, wait(100)]);
}

/**
 * What the current page starts with, to be found again when the resource is laid out
 * differently: at another size, or after a change to the settings. It's the `range` of the
 * content there, if any, and the `progression` in the resource.
 */
var position;

/**
 * Where `restorePosition()` last scrolled to, which isn't a new position.
 */
var restoredOffset;

/**
 * The size of the window `position` was last seen at. While the window is changing size, it
 * keeps for a moment the offset it had at the old one, which is no place the reader went to.
 */
var settledSize;

/**
 * Offset of the page being turned to, until it is reached.
 */
var turnOffset;

/**
 * Notes that the reader is turning to the page at the given offset, which is
 * their new position even if the page is laid out differently on the way there.
 */
export function willTurnTo(offset) {
  if (isScrollModeEnabled() || settledSize !== windowSize()) {
    return;
  }
  restoredOffset = undefined;
  position = {
    progression: Math.abs(offset) / document.scrollingElement.scrollWidth,
  };
  turnOffset = offset;
  rememberTurnedPage();
}

/**
 * Remembers what the page being turned to starts with once it is reached.
 */
function rememberTurnedPage() {
  if (
    turnOffset === undefined ||
    Math.abs(window.scrollX - turnOffset) > 1 ||
    settledSize !== windowSize()
  ) {
    return;
  }
  rememberPosition();
  // It isn't new to `rememberSettledPosition()`.
  restoredOffset = window.scrollX;
}

function windowSize() {
  return `${window.innerWidth}x${window.innerHeight}`;
}

function rememberPosition({ range, progression } = {}) {
  restoredOffset = undefined;
  turnOffset = undefined;
  settledSize = windowSize();
  if (isScrollModeEnabled()) {
    position = undefined;
    return;
  }
  const isEdge = progression === 0 || progression === 1;
  position = {
    range: range || (isEdge ? undefined : rangeAtPageStart()),
    progression: isEdge
      ? progression
      : Math.abs(window.scrollX) / document.scrollingElement.scrollWidth,
  };
}

const rememberSettledPosition = debounce(100, function () {
  settlePendingLayout();
  if (
    window.scrollX !== restoredOffset &&
    settledSize === windowSize() &&
    (isScrollModeEnabled() || isAtPage())
  ) {
    rememberPosition();
  }
});

/**
 * Whether the window shows a whole page, instead of parts of two.
 */
function isAtPage() {
  const offset = Math.abs(window.scrollX) % window.innerWidth;
  return Math.min(offset, window.innerWidth - offset) <= 1;
}

/**
 * Goes back to the current page if the window came to rest between two.
 *
 * After changing size, the web view can scroll to where it was before, which is no page at the new
 * size. This comes after `restorePosition()`.
 */
export function settleOnPage() {
  if (!isScrollModeEnabled() && !isAtPage()) {
    restorePosition();
  }
}

function restorePosition() {
  turnOffset = undefined;
  settledSize = windowSize();
  if (isScrollModeEnabled()) {
    return;
  }
  if (!position) {
    snapCurrentPosition();
    return;
  }
  const rect = position.range && firstRect(position.range);
  const offset = rect
    ? offsetOfRect(rect)
    : position.progression *
      document.scrollingElement.scrollWidth *
      (isRTL() ? -1 : 1);
  scrollTo({ left: snapOffset(offset) });
  restoredOffset = window.scrollX;
}

/**
 * Finds the first content on the current page.
 */
function rangeAtPageStart() {
  const page = window.getComputedStyle(document.documentElement);
  const body = window.getComputedStyle(document.body);
  const x = isRTL()
    ? window.innerWidth - parseFloat(body.paddingRight) - 1
    : parseFloat(body.paddingLeft) + 1;
  const bottom = window.innerHeight - parseFloat(page.paddingBottom);

  for (let y = parseFloat(page.paddingTop) + 1; y < bottom; y += 8) {
    const range = document.caretRangeFromPoint(x, y);
    if (!range) {
      continue;
    }
    const { startContainer: node, startOffset: offset } = range;
    if (node.nodeType === Node.TEXT_NODE) {
      range.setEnd(node, Math.min(offset + 8, node.length));
    } else if (node.childNodes[offset]) {
      range.selectNode(node.childNodes[offset]);
    }
    const rect = firstRect(range);
    if (rect && rect.right > 0 && rect.left < window.innerWidth) {
      return range;
    }
  }
  return undefined;
}

function firstRect(range) {
  return Array.from(range.getClientRects()).find(
    (rect) => rect.width > 0 && rect.height > 0
  );
}

/**
 * The offset of the content at the given rect, from the edge the resource is read from.
 */
function offsetOfRect(rect) {
  return (
    window.scrollX + (isRTL() ? rect.right - window.innerWidth : rect.left)
  );
}

/**
 * An invisible point which extends the resource when it's away from the edge.
 *
 * It's in the page from before the first layout and out of the flow of the text, because
 * adding, removing or moving anything in there lays out the whole resource again.
 */
const endPoint = document.createElement("div");
endPoint.id = "readium-end-point";
endPoint.style.cssText =
  "all: initial; position: absolute; top: 0; width: 1px; height: 1px; visibility: hidden; pointer-events: none;";

document.addEventListener("DOMContentLoaded", function () {
  if (readium.isReflowable) {
    document.documentElement.appendChild(endPoint);
    moveEndPoint(0);
  }
});

function moveEndPoint(offset) {
  const rtl = isRTL();
  endPoint.style.left = rtl ? "auto" : `${offset}px`;
  endPoint.style.right = rtl ? `${offset}px` : "auto";
}

/**
 * Having an odd number of columns when displaying two columns per screen causes snapping and page
 * turning issues. To fix this, we make room for a blank column at the end of the resource.
 */
function evenOutColumns() {
  moveEndPoint(0);
  if (isScrollModeEnabled() || getColumnCountPerScreen() != 2) {
    return;
  }
  const pageWidth = window.innerWidth;
  const columnCount = Math.round(
    document.scrollingElement.scrollWidth / (pageWidth / 2)
  );
  if (columnCount % 2 === 1) {
    moveEndPoint(((columnCount + 1) / 2) * pageWidth - 1);
  }
}

var ticking = false;

/**
 * First and last progressions in range [0 - 1].
 * Expects an object {first, last}
 */
function notifyProgressions(progressions) {
  webkit.messageHandlers.progressionChanged.postMessage(progressions);
}

window.addEventListener("scroll", onScroll);

/**
 * The first and last progressions in view, or nothing if the window is hidden.
 */
export function currentProgressions() {
  settlePendingLayout();
  const root = document.scrollingElement;
  if (root.scrollWidth === 0 || root.scrollHeight === 0) {
    return undefined;
  }

  if (isScrollModeEnabled() && !isVerticalWritingMode()) {
    return {
      first: window.scrollY / root.scrollHeight,
      last: (window.scrollY + window.innerHeight) / root.scrollHeight,
    };
  }

  const scrollX = isRTL() ? Math.abs(window.scrollX) : window.scrollX;
  return {
    first: scrollX / root.scrollWidth,
    last: (scrollX + window.innerWidth) / root.scrollWidth,
  };
}

function onScroll() {
  if (readium.isFixedLayout) {
    return;
  }
  rememberTurnedPage();
  rememberSettledPosition();

  // The navigator follows the pages from the scroll view.
  if (isScrollModeEnabled()) {
    notifyProgressionsOnNextFrame();
  }
}

function notifyProgressionsOnNextFrame() {
  if (!ticking) {
    window.requestAnimationFrame(function () {
      ticking = false;
      // As they are now. Before a resource is laid out all of it is a single page, and the
      // navigator would take the reader to be at the start.
      const progressions = currentProgressions();
      if (progressions) {
        notifyProgressions(progressions);
      }
    });
  }
  ticking = true;
}

document.addEventListener(
  "selectionchange",
  debounce(50, function () {
    webkit.messageHandlers.selectionChanged.postMessage(getCurrentSelection());
  })
);

export function getColumnCountPerScreen() {
  return parseInt(
    window
      .getComputedStyle(document.documentElement)
      .getPropertyValue("column-count")
  );
}

export function isScrollModeEnabled() {
  const style = document.documentElement.style;
  return style.getPropertyValue("--USER__view").trim() == "readium-scroll-on";
}

export function isVerticalWritingMode() {
  const writingMode = window
    .getComputedStyle(document.documentElement)
    .getPropertyValue("writing-mode");
  return writingMode.startsWith("vertical");
}

export function isRTL() {
  const style = window.getComputedStyle(document.documentElement);
  return (
    style.getPropertyValue("direction") == "rtl" ||
    style.getPropertyValue("writing-mode") == "vertical-rl"
  );
}

// Scroll to the given TagId in document and snap.
export function scrollToId(id, animated) {
  let element = document.getElementById(id);
  if (!element) {
    return false;
  }

  let range = document.createRange();
  range.selectNodeContents(element);
  if (!firstRect(range)) {
    range.selectNode(element);
  }
  return scrollToRect(element.getBoundingClientRect(), range, animated);
}

// Progression must be in the range [0 - 1], 0-100%.
export function scrollToPosition(progression, dir, animated) {
  if (progression < 0 || progression > 1) {
    console.error(
      `Expected a valid progression in scrollToPosition, got ${progression}`
    );
    return;
  }

  if (isScrollModeEnabled()) {
    if (!isVerticalWritingMode()) {
      let offset = document.scrollingElement.scrollHeight * progression;
      scrollTo({ top: offset, animated });
    } else {
      let offset = document.scrollingElement.scrollWidth * progression;
      scrollTo({ left: -offset, animated });
    }
  } else {
    var documentWidth = document.scrollingElement.scrollWidth;
    var factor = dir == "rtl" ? -1 : 1;
    let offset = documentWidth * progression * factor;
    scrollTo({ left: snapOffset(offset), animated });
    rememberPosition({ progression: Number(progression) });
  }
}

// Scrolls to the first occurrence of the given text snippet.
//
// The expected text argument is a Locator object, as defined here:
// https://readium.org/architecture/models/locators/
export function scrollToLocator(locator, animated) {
  let range = rangeFromLocator(locator);
  if (!range) {
    return false;
  }
  return scrollToRange(range, animated);
}

function scrollToRange(range, animated) {
  return scrollToRect(range.getBoundingClientRect(), range, animated);
}

function scrollToRect(rect, range, animated) {
  if (isScrollModeEnabled()) {
    scrollTo({ top: rect.top + window.scrollY, animated });
  } else {
    scrollTo({ left: snapOffset(offsetOfRect(rect)), animated });
    rememberPosition({ range });
  }

  return true;
}

// Returns false if the page is already at the left-most scroll offset.
export function scrollLeft(dir, animated) {
  var isRTL = dir == "rtl";
  var documentWidth = document.scrollingElement.scrollWidth;
  var pageWidth = window.innerWidth;
  var offset = window.scrollX - pageWidth;
  var minOffset = isRTL ? -(documentWidth - pageWidth) : 0;
  return scrollToOffset(Math.max(offset, minOffset), animated);
}

// Returns false if the page is already scrolled at the right-most scroll
// offset.
export function scrollRight(dir, animated) {
  var isRTL = dir == "rtl";
  var documentWidth = document.scrollingElement.scrollWidth;
  var pageWidth = window.innerWidth;
  var offset = window.scrollX + pageWidth;
  var maxOffset = isRTL ? 0 : documentWidth - pageWidth;
  return scrollToOffset(Math.min(offset, maxOffset), animated);
}

// Scrolls to the given left offset.
// Returns false if the page scroll position is already close enough to the given offset.
function scrollToOffset(offset, animated) {
  var currentOffset = window.scrollX;
  var pageWidth = window.innerWidth;

  // In some case the scrollX cannot reach the position respecting to innerWidth
  var diff = Math.abs(currentOffset - offset) / pageWidth;
  var moved = diff > 0.01;

  if (moved) {
    scrollTo({ left: offset, animated });
  }

  return moved;
}

// Scrolls to the given position.
function scrollTo({ left, top, animated } = {}) {
  document.scrollingElement.scrollTo({
    left,
    top,
    behavior: animated ? "smooth" : "instant",
  });
}

// Snap the offset to the screen width (page width).
function snapOffset(offset) {
  const delta = isRTL() ? -1 : 1;
  const value = offset + delta;
  return value - (value % window.innerWidth);
}

function snapCurrentPosition() {
  if (isScrollModeEnabled()) {
    return;
  }
  var currentOffset = window.scrollX;
  var currentOffsetSnapped = snapOffset(currentOffset + 1);

  document.scrollingElement.scrollLeft = currentOffsetSnapped;
}

export function rangeFromLocator(locator) {
  try {
    let locations = locator.locations;
    let text = locator.text;
    if (text && text.highlight) {
      var root;
      if (locations && locations.cssSelector) {
        root = document.querySelector(locations.cssSelector);
      }
      if (!root) {
        root = document.body;
      }

      let anchor = new TextQuoteAnchor(root, text.highlight, {
        prefix: text.before,
        suffix: text.after,
      });

      return anchor.toRange();
    }

    if (locations) {
      var element = null;

      if (!element && locations.cssSelector) {
        element = document.querySelector(locations.cssSelector);
      }

      if (!element && locations.fragments) {
        for (const htmlId of locations.fragments) {
          element = document.getElementById(htmlId);
          if (element) {
            break;
          }
        }
      }

      if (element) {
        let range = document.createRange();
        range.setStartBefore(element);
        range.setEndAfter(element);
        return range;
      }
    }
  } catch (e) {
    logError(e);
  }

  return null;
}

/// User Settings.

export function setCSSProperties(properties) {
  for (const name in properties) {
    setStyleProperty(name, properties[name]);
  }
  updateSettingClasses();
  if (readium.isReflowable && document.readyState === "complete") {
    settleLayoutInNextFrame();
  }
}

// For setting user setting.
export function setProperty(key, value) {
  setStyleProperty(key, value);
  updateSettingClasses();
}

// For removing user setting.
export function removeProperty(key) {
  setProperty(key, null);
}

function setStyleProperty(key, value) {
  const style = document.documentElement.style;
  if (value === null) {
    style.removeProperty(key);
  } else {
    // The `!important` annotation is added with `setProperty()` because if
    // it's part of the `value`, it will be ignored by the Web View.
    style.setProperty(key, value, "important");
  }
}

/**
 * The classes of the root which stand for the user settings in its style.
 */
var settingClasses = [];

/**
 * Updates the classes Readium CSS applies the user settings by, for example `readium-night-on`,
 * `readium-lineHeight` and `readium-textAlign-left`.
 *
 * As published, Readium CSS looks for the settings in the text of the root's style instead, with
 * selectors like `:root[style*="readium-night-on"] p`. Doing so for every rule and every element
 * took most of the time spent on the styles of a chapter.
 */
export function updateSettingClasses() {
  const root = document.documentElement;
  if (!root?.style) {
    return;
  }

  const classes = [];
  for (const property of root.style) {
    if (!property.startsWith("--USER__")) {
      continue;
    }
    const name = property.replace("--USER__", "");
    const value = root.style.getPropertyValue(property).trim();
    classes.push(`readium-${name}`);
    if (/^readium-\w+-on$/.test(value)) {
      classes.push(value);
    } else if (name === "colCount" || name === "textAlign") {
      classes.push(`readium-${name}-${value}`);
    } else if (name === "fontFamily") {
      for (const font of ["AccessibleDfA", "IA Writer Duospace"]) {
        if (value.includes(font)) {
          classes.push(`readium-font-${font.replaceAll(" ", "")}`);
        }
      }
    }
  }

  root.classList.remove(...settingClasses.filter((c) => !classes.includes(c)));
  root.classList.add(...classes);
  settingClasses = classes;
}

/// Toolkit

function debounce(delay, func) {
  var timeout;
  return function () {
    var self = this;
    var args = arguments;
    function callback() {
      func.apply(self, args);
      timeout = null;
    }
    clearTimeout(timeout);
    timeout = setTimeout(callback, delay);
  };
}

export function log() {
  var message = Array.prototype.slice.call(arguments).join(" ");
  webkit.messageHandlers.log.postMessage(message);
}

export function logErrorMessage(msg) {
  logError(new Error(msg));
}

export function logError(e) {
  webkit.messageHandlers.logError.postMessage({
    message: e.message,
  });
}

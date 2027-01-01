// Adapted from Drishi Feed’s EPUB shell. Publisher content stays in sandboxed frames.
const send = (type, data = {}) => window.webkit.messageHandlers.reader.postMessage({ type, ...data });
let book, rendition, toc, hits = [], hitIndex = -1, searchGeneration = 0;
let openingPublication = true, turningPage = false;
let appearance, locationsPending = true, fixedLayout = false;
function styleChapter(contents) {
    if (fixedLayout || !appearance) return;
    const doc = contents.document;
    let style = doc.getElementById("drishi-feed-typography");
    if (!style) {
        style = doc.createElementNS("http://www.w3.org/1999/xhtml", "style");
        style.id = "drishi-feed-typography";
        doc.head.appendChild(style);
    }
    const { font, alignment } = appearance;
    const family = font === "system" ? "system-ui" : CSS.escape(font || "");
    const fontRule = font && font !== "publisher" ? `body, p, li, blockquote, h1, h2, h3, h4, h5, h6 {font-family:${family} !important}` : "";
    const alignRule = ["left","right","center","justify"].includes(alignment) ? `p, li, blockquote {text-align:${alignment} !important}` : "";
    // The native viewport supplies the full page margins. Keep the book’s paragraph
    // indents, block quotations and other spacing within that column.
    const pageEdges = "html, body {margin-left:0 !important; margin-right:0 !important; padding-left:0 !important; padding-right:0 !important}";
    style.textContent = pageEdges + fontRule + alignRule;
}
async function theme(settings) {
    const previous = appearance;
    const reflow = !fixedLayout && previous && ["font","size","alignment"].some(key => previous[key] !== settings[key]);
    const anchor = reflow && rendition?.currentLocation()?.start?.cfi;
    appearance = settings;
    document.body.style.background = settings.background;
    if (!rendition) return;
    rendition.themes.override("color", settings.text, true);
    rendition.themes.override("background-color", settings.background, true);
    if (fixedLayout) return;
    rendition.themes.override("font-size", settings.size + "px", true);
    rendition.themes.override("line-height", "1.55", true);
    const contents = rendition.getContents();
    contents.forEach(styleChapter);
    if (anchor) {
        await Promise.all(contents.map(c => c.document.fonts.ready));
        await new Promise(requestAnimationFrame);
        if (appearance === settings) {
            for (const view of rendition.views().displayed()) view.expand();
            await rendition.display(anchor);
        }
    }
}
function chapters(nav) {
    const result = [];
    function visit(items) {
        for (const item of items) {
            const section = book.spine.get(item.href.split("#")[0]);
            if (section) result.push({ title: item.label.trim(), href: item.href, spine: section.index });
            visit(item.subitems || []);
        }
    }
    visit(nav.toc);
    return result.length ? result : book.spine.spineItems.map((s, i) => ({
        title: "Chapter " + (i + 1), href: s.href, spine: i
    }));
}
async function loadPublication(...args) {
    // WebKit pauses pagination frames when the window is hidden or the Mac locks.
    let clock, visibleSeconds = 0;
    try {
        await Promise.race([openBook(...args), new Promise((_, reject) => {
            clock = setInterval(() => {
                if (!document.hidden && ++visibleSeconds >= 45)
                    reject(Error("This EPUB could not be opened. Check the file and retry."));
            }, 1000);
        })]);
    } finally { clearInterval(clock); }
}
async function openBook(bytes, start, settings, fitPage = false, scrollOffset = null) {
    book = ePub();
    // Validate epub.js's own ZIP directory before it inflates any publication resources.
    const unarchive = book.unarchive.bind(book);
    book.unarchive = async (input, encoding) => {
        await unarchive(input, encoding);
        await validateArchive(book.archive.zip);
    };
    await book.open(bytes, "base64");
    await book.ready;
    toc = chapters(await book.loaded.navigation);
    if (!toc.length) throw Error("This book has no chapters.");
    fixedLayout = book.package.metadata.layout === "pre-paginated";
    book.spine.hooks.content.register(cleanChapter);
    createRendition(fitPage);
    await theme(settings);
    await displayOpeningPage(start || undefined);
    if (start) {
        // Loading adjacent sections and applying publisher styles can move the
        // viewport after the first display, particularly at a chapter boundary.
        await Promise.all(rendition.getContents().map(c => c.document.fonts.ready));
        await new Promise(requestAnimationFrame);
        await rendition.display(start);
        if (!fitPage && Number.isFinite(scrollOffset)) {
            const range = rendition.getRange(start);
            if (range) {
                const container = rendition.manager.container;
                const frame = range.startContainer.ownerDocument.defaultView.frameElement;
                const top = frame.getBoundingClientRect().top + range.getBoundingClientRect().top;
                container.scrollTop += top - container.getBoundingClientRect().top - scrollOffset;
            }
        }
    }
    openingPublication = false;
    rendition.reportLocation();
    send("ready", { chapters:toc.map(t => t.title), fixedLayout, width:rendition.settings.width, height:rendition.settings.height });
    indexLocations().catch(() => {}).finally(() => {
        locationsPending = false;
        rendition.reportLocation();
    });
}
let renditionHooks = [];
function createRendition(fitPage) {
    const hooks = book.spine.hooks.content;
    const existing = new Set(hooks.list());
    rendition = book.renderTo("book", { width:innerWidth, height:innerHeight, resizeOnOrientationChange:false, gap:0, manager:fitPage ? "default" : "continuous", spread:"none", flow:fitPage ? "paginated" : "scrolled", allowScriptedContent:false });
    renditionHooks = hooks.list().filter(hook => !existing.has(hook));
    rendition.hooks.render.register(containOffscreenText);
    rendition.hooks.content.register(contents => {
        styleChapter(contents);
        contents.document.addEventListener("wheel", pageWheel, { passive:false });
    });
    rendition.on("displayError", () => send("error", {message:"This chapter could not be opened."}));
    rendition.on("relocated", loc => {
        if (openingPublication || pendingResizeAnchor || turningPage) return;
        const anchor = visibleTextPosition();
        const {index, displayed} = loc.start;
        const cfi = anchor?.cfi ?? loc.start.cfi;
        const contents = rendition.getContents().find(c => c.sectionIndex === index);
        const current = contents?.document;
        let chapter = toc.findIndex(t => t.spine >= index);
        if (chapter < 0 || toc[chapter].spine > index) chapter = Math.max(0, (chapter < 0 ? toc.length : chapter) - 1);
        for (let i = chapter + 1; i < toc.length && toc[i].spine === index; i++) {
            const id = toc[i].href.split("#")[1];
            const el = id && current?.getElementById(decodeURIComponent(id));
            if (el && contents.epubcfi.compare(contents.cfiFromNode(el), loc.end.cfi) <= 0) chapter = i;
        }
        const total = book.locations.length();
        const location = total ? book.locations.locationFromCfi(cfi) + 1 : 0;
        const estimate = (index + (displayed.page - 1) / Math.max(1, displayed.total)) / book.spine.length;
        const progress = loc.atEnd ? 1 : total ? book.locations.percentageFromLocation(location - 1) : estimate;
        send("position", { cfi, scrollOffset:!fitPage && anchor ? anchor.top : null, chapter, atStart:loc.atStart, atEnd:loc.atEnd, page:index + 1, progress, location, total, locationsPending,
            displayPage:displayed.page, displayTotal:displayed.total,
            chapterPages:toc[chapter].spine === index && !toc[chapter].href.includes("#") &&
                toc[chapter+1]?.spine !== index });
    });
}
let pendingResizeAnchor;
function resizeToViewport(width, height) {
    return inReadingOrder(() => resizeRendition(width, height));
}
async function resizeRendition(width, height) {
    width = Math.round(width);
    height = Math.round(height);
    if (!rendition?.manager?.container || width <= 0 || height <= 0) return;
    if (rendition.settings.width === width && rendition.settings.height === height) return;
    const anchor = visibleTextAnchor() || rendition.location?.start?.cfi;
    pendingResizeAnchor = anchor;
    try {
        rendition.resize(width, height, anchor);
        // epub.js recreates the iframe and initially locates the target before
        // chapter styling completes. Keep the native snapshot until the final paint.
        await rendition.q.enqueue(async () => {
            await Promise.all(rendition.getContents().map(c => c.document.fonts.ready));
            await new Promise(requestAnimationFrame);
        });
        if (anchor) await rendition.display(anchor);
        await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
    } finally {
        pendingResizeAnchor = undefined;
        rendition.reportLocation();
    }
}

// A paginated CFI from epub.js can point into the preceding column. Hit-test the
// first visible line in the chapter iframe, using its own document coordinates.
function visibleTextAnchor() { return visibleTextPosition()?.cfi; }

function visibleTextPosition() {
    const viewport = rendition.manager.container.getBoundingClientRect();
    for (const c of rendition.getContents()) {
        const frame = c.window.frameElement.getBoundingClientRect();
        const left = Math.max(0, viewport.left - frame.left);
        const right = Math.min(frame.width, viewport.right - frame.left);
        const top = Math.max(0, viewport.top - frame.top);
        const bottom = Math.min(frame.height, viewport.bottom - frame.top);
        if (left >= right || top >= bottom) continue;
        const rtl = c.window.getComputedStyle(c.document.body).direction === "rtl";
        for (let y = top + 2; y < bottom; y += 6) {
            for (let offset = 2; offset < right - left; offset += 12) {
                const x = rtl ? right - offset : left + offset;
                const range = c.document.caretRangeFromPoint(x, y);
                if (range?.startContainer.nodeType !== Node.TEXT_NODE) continue;
                const rect = range.getBoundingClientRect();
                if (!rect.height || rect.top < top - 1 || y < rect.top || y > rect.bottom ||
                    rect.left < left || rect.left >= right || Math.abs(rect.left - x) > 12) continue;
                return { cfi:c.cfiFromRange(range), top:frame.top + rect.top - viewport.top };
            }
        }
    }
}
// display() finishes before epub.js records the visible location. A resize clears
// the chapter frames, and epub.js can only restore them once it has that location.
function displayOpeningPage(target) {
    return new Promise((resolve, reject) => {
        const display = () => rendition.display(target).catch(failed);
        function cleanup() {
            rendition.off("resized", display);
            rendition.off("relocated", located);
            rendition.off("displayError", failed);
        }
        function located() { cleanup(); resolve(); }
        function failed(error) { cleanup(); reject(error); }
        rendition.on("resized", display);
        rendition.on("relocated", located);
        rendition.on("displayError", failed);
        display();
    });
}

async function validateArchive(zip) {
    // Inspect archive sizes before inflating chapter content or images, including linked books.
    const entries = Object.values(zip.files);
    if (entries.length > 10000 || entries.reduce((n, f) => n + (f._data?.uncompressedSize || 0), 0) > 512 * 1024 * 1024)
        throw Error("This EPUB exceeds the expanded book size limit.");
    if (await zip.file("mimetype")?.async("string") !== "application/epub+zip") throw Error("Invalid EPUB file.");
    const encryption = zip.file("META-INF/encryption.xml");
    if (encryption) {
        const xml = new DOMParser().parseFromString(await encryption.async("string"), "application/xml");
        const methods = Array.from(xml.getElementsByTagNameNS("*", "EncryptionMethod"));
        const fonts = ["http://www.idpf.org/2008/embedding", "http://ns.adobe.com/pdf/enc#RC"];
        if (methods.some(m => !fonts.includes(m.getAttribute("Algorithm")))) throw Error("DRM-protected EPUBs cannot be opened.");
    }
}
function cleanChapter(doc) {
    doc.querySelectorAll("script,iframe,object,embed,form,meta[http-equiv]").forEach(el => el.remove());
}
async function indexLocations() {
    // Parse separate documents so indexing never unloads a section used by search or rendering.
    const locations = [];
    for (const section of book.spine.spineItems) {
        if (!section.linear) continue;
        // Give layout and incoming scroll events a turn between chapters.
        await new Promise(resolve => {
            if (window.requestIdleCallback) requestIdleCallback(resolve, {timeout: 200});
            else setTimeout(resolve, 16);
        });
        const doc = await book.load(section.url);
        cleanChapter(doc);
        const anchors = book.locations.parse(doc.documentElement, section.cfiBase, 512);
        if (!anchors.length) anchors.push(section.cfiFromElement(doc.body || doc.documentElement));
        for (const anchor of anchors) locations.push(anchor);
    }
    book.locations.load(locations);
}
async function goLocation(number) {
    if (Number.isInteger(number) && number >= 1 && number <= book.locations.length()) {
        await rendition.display(book.locations.cfiFromLocation(number - 1));
    }
}
// Some publishers hide accessible headings thousands of pixels off the page.
// epub.js measures a DOM Range, so those headings can create dozens of empty pages.
function containOffscreenText(view) {
    const contents = view.contents;
    if (!contents || view.layout.name === "pre-paginated") return;
    const range = contents.document.createRange();
    range.selectNodeContents(contents.document.body);
    const bounds = range.getBoundingClientRect();
    if (bounds.left >= -innerWidth && bounds.top >= -innerHeight) return;
    const hidden = Array.from(contents.document.body.querySelectorAll("*")).filter(node => {
        const css = contents.window.getComputedStyle(node);
        return css.position === "absolute" &&
            (parseFloat(css.left) < -innerWidth || parseFloat(css.top) < -innerHeight);
    });
    for (const node of hidden) {
        node.style.setProperty("inset", "auto", "important");
        node.style.setProperty("clip-path", "inset(50%)", "important");
        node.style.setProperty("width", "1px", "important");
        node.style.setProperty("height", "1px", "important");
        node.style.setProperty("overflow", "hidden", "important");
    }
    if (hidden.length) view.expand();
}
// Changing managers and resizing both rebuild chapter frames. Serialize those
// operations with page turns so an older display cannot undo the user's input.
let layoutWork = Promise.resolve();
function inReadingOrder(action) {
    const result = layoutWork.then(action);
    layoutWork = result.catch(() => {});
    return result;
}
function setTheme(settings) {
    return inReadingOrder(() => theme(settings));
}
function setFitPage(enabled) {
    return inReadingOrder(() => changeFlow(enabled));
}
async function changeFlow(enabled) {
    const flow = enabled ? "paginated" : "scrolled";
    if (rendition.settings.flow === flow) return;
    const target = visibleTextAnchor() || rendition.location?.start?.cfi;
    openingPublication = true;
    try {
        renditionHooks.forEach(hook => book.spine.hooks.content.deregister(hook));
        rendition.destroy();
        createRendition(enabled);
        await theme(appearance);
        await displayOpeningPage(target);
        if (target) await rendition.display(target);
    } finally {
        openingPublication = false;
        rendition.reportLocation();
    }
}

// A trackpad sends many wheel events per gesture, including its momentum tail.
let lastWheel = -Infinity, wheelDistance = 0, wheelTurned = false;
function pageWheel(event) {
    if (rendition?.settings.flow !== "paginated" || event.ctrlKey || event.metaKey) return;
    const now = performance.now();
    if (now - lastWheel > 160) { wheelDistance = 0; wheelTurned = false; }
    lastWheel = now;
    const horizontal = Math.abs(event.deltaX) > Math.abs(event.deltaY);
    const delta = horizontal ? event.deltaX * (book.package.metadata.direction === "rtl" ? -1 : 1) : event.deltaY;
    if (!delta) return;
    event.preventDefault();
    wheelDistance += event.deltaMode === WheelEvent.DOM_DELTA_PIXEL ? delta : Math.sign(delta) * 24;
    if (!wheelTurned && Math.abs(wheelDistance) >= 20) {
        wheelTurned = true;
        turn(Math.sign(wheelDistance));
    }
}
document.addEventListener("wheel", pageWheel, { passive:false });
// A turn uses the same queue for keyboard, chevrons and trackpad. Skip the
// intermediate curls when repeated input has already queued another turn.
let queuedTurns = 0;
function turn(delta) {
    queuedTurns++;
    return inReadingOrder(async () => {
        queuedTurns--;
        if (rendition.settings.flow === "paginated") return turnPage(delta, queuedTurns === 0);
        const manager = rendition.manager;
        const container = manager.container;
        const height = container.clientHeight;
        if (!height) return;
        const chapter = manager.visible()[0]?.contents;
        const lineHeight = chapter && parseFloat(chapter.window.getComputedStyle(chapter.document.body).lineHeight);
        const overlap = Math.min(lineHeight || 24, height / 2);
        const step = Math.max(1, height - Math.round(overlap));
        const remaining = delta > 0 ? container.scrollHeight - container.scrollTop - height : container.scrollTop;
        if (remaining < step) {
            // At the loaded edge, allow epub.js to append or prepend the adjoining spine item.
            await manager.check(0, height);
        }
        container.scrollTop += delta * step;
        rendition.reportLocation();
    });
}
async function turnPage(delta, animate) {
    const forward = delta > 0;
    const before = await rendition.currentLocation();
    if (forward ? before?.atEnd : before?.atStart) return;

    const bridge = window.webkit.messageHandlers.pageTurn;
    const left = forward !== (book.package.metadata.direction === "rtl");
    const covered = bridge && animate
        ? await bridge.postMessage({phase:"begin", left}).catch(() => false)
        : false;
    turningPage = covered;
    let changed = false;
    try {
        await (forward ? rendition.next() : rendition.prev());
        if (covered) {
            const after = await rendition.currentLocation();
            changed = !!after?.start && (after.start.cfi !== before?.start?.cfi ||
                after.start.displayed.page !== before?.start?.displayed.page);
            // Give the incoming live page time to paint behind the snapshot.
            if (changed) await new Promise(resolve => {
                const timeout = setTimeout(resolve, 90);
                requestAnimationFrame(() => requestAnimationFrame(() => {
                    clearTimeout(timeout);
                    resolve();
                }));
            });
        }
    } finally {
        if (covered) {
            try { await bridge.postMessage({phase:"finish", changed}); }
            finally {
                turningPage = false;
                rendition.reportLocation();
            }
        }
    }
}
function showAISource(cfi) { return inReadingOrder(() => rendition.display(cfi)); }
function goChapter(i) { return inReadingOrder(() => rendition.display(toc[i].href)); }
async function findText(query) {
    const generation = ++searchGeneration;
    hits = []; hitIndex = -1;
    if (query.trim()) {
        for (const section of book.spine.spineItems) {
            if (generation !== searchGeneration) return;
            await section.load(book.load.bind(book));
            if (generation !== searchGeneration) return;
            hits.push(...section.find(query).map(hit => hit.cfi));
            if (!rendition.getContents().some(c => c.sectionIndex === section.index)) section.unload();
        }
    }
    if (generation !== searchGeneration) return;
    if (hits.length) await stepMatch(1);
    else send("matches", {count:0, index:0});
}
let markedMatch;
function stepMatch(delta) {
    return inReadingOrder(() => displayMatch(delta));
}
async function displayMatch(delta) {
    if (!hits.length) return;
    hitIndex = (hitIndex + delta + hits.length) % hits.length;
    await rendition.display(hits[hitIndex]);
    const range = rendition.getRange(hits[hitIndex]);
    if (range && range.startContainer.ownerDocument.defaultView.CSS.highlights) {
        const registry = range.startContainer.ownerDocument.defaultView.CSS.highlights;
        markedMatch?.delete("searchmatch");
        registry.set("searchmatch", new range.startContainer.ownerDocument.defaultView.Highlight(range));
        markedMatch = registry;
        rendition.getContents().forEach(c => c.addStylesheetRules({"::highlight(searchmatch)":{background:"#efa93e", color:"#252924"}}));
    }
    send("matches", {count:hits.length, index:hitIndex + 1});
}
function clearFind() { searchGeneration++; hits = []; markedMatch?.delete("searchmatch"); }

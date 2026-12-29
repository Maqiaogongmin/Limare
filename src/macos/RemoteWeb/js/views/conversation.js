import { h, clear, icon } from '../dom.js';
import { openConversationActions } from './conversation-actions.js';
import { renderMessage } from './message.js';
import { groupTranscript, currentFold, renderEntry, entryIDs, finishedCompactionLine, currentCompactionLine, shouldFillViewport, shouldPreloadOnScroll } from './transcript.js';
import { loadMarkdown, isMarkdownReady } from '../markdown.js';
import { runBadge } from './list.js';
import { t } from '../i18n.js';

function isActive(runState) {
  const status = runState && runState.run && runState.run.status;
  return status === 'running' || status === 'paused' || status === 'queued';
}

// Match ComposerQuote on the Mac, preserving the existing draft and internal blank lines.
export function appendQuote(draft, selection) {
  const text = selection.replace(/^[\r\n]+|[\r\n]+$/g, '');
  if (!text.trim()) return draft;
  const quote = text.replace(/\r\n?/g, '\n').split('\n').map((line) => line ? `> ${line}` : '>').join('\n');
  const separator = !draft || draft.endsWith('\n\n') ? '' : draft.endsWith('\n') ? '\n' : '\n\n';
  return `${draft}${separator}${quote}\n\n`;
}

const MAX_TARGET_LOAD_PAGES = 8;
const BOTTOM_THRESHOLD_PX = 80;
const TARGET_HIGHLIGHT_MS = 2400;

/// One conversation: messages, the run's controls and the composer (new conversations start
/// from the list page's composer). Everything shown comes from the store; the view keeps only
/// scroll position and open disclosures. The store holds the latest page of messages; older
/// pages are asked for when the reader scrolls near the top. Messages are drawn in the Mac's
/// entries (`groupTranscript`): a finished turn folds its work away and shows its answer.
export class ConversationView {
  constructor({ store, connection, conversationID, composer, targetMessageID = null }) {
    this.store = store;
    this.connection = connection;
    this.conversationID = conversationID;
    this.ui = { openTools: new Set(), openReasoning: new Set(), openHistory: new Set() };
    this.loadingEarlier = false;
    this.suppressScrollLoad = false;
    this.pendingMessages = new Map(); // upserts waiting for the next frame
    this.frozen = null; // the last turn's fold while the reader is away from the bottom
    this.wasActive = null;
    this.targetMessageID = targetMessageID;
    this.targetLoadPages = 0;
    this.targetAborted = false;
    this.planOpen = true;

    this.title = h('h1', {}, '');
    this.project = h('div', { class: 'topbar-project', hidden: true });
    this.badge = h('span');
    this.messages = h('div', { class: 'messages' }, h('div', { class: 'loading' }, t('Loading…')));
    this.scrollBottomButton = h('button', {
      type: 'button',
      class: 'scroll-bottom',
      hidden: true,
      'aria-label': t('Scroll to bottom'),
      onclick: () => {
        this.targetAborted = true;
        this.setScrollTopProgrammatically(this.messages.scrollHeight);
        this.updateFreeze();
        this.updateScrollBottomButton();
      },
    }, icon('down', 18));
    this.messagesWrap = h('div', { class: 'messages-wrap' }, this.messages, this.scrollBottomButton);
    this.planbar = h('div', { class: 'planbar', hidden: true });
    this.runbar = h('div', { class: 'runbar', hidden: true });
    this.queuebar = h('div', { class: 'runbar queue', hidden: true });
    this.questionSlot = h('div', { class: 'question-slot' }); // filled by renderQuestion
    this.composer = composer;
    this.quoteButton = h('button', { type: 'button', class: 'quote-selection', hidden: true,
      onpointerdown: (event) => event.preventDefault(), onclick: () => this.quote() }, t('Quote'));
    this.selectionListener = () => this.updateSelection();
    document.addEventListener('selectionchange', this.selectionListener);
    this.composer.render();
    this.earlier = h('button', { class: 'earlier', type: 'button', hidden: true, onclick: () => this.loadEarlier() }, t('Load Earlier Messages'));
    this.messages.addEventListener('scroll', () => {
      this.loadEarlierIfNearTop();
      this.updateFreeze();
      this.updateScrollBottomButton();
    }, { passive: true });
    const abortTarget = () => { this.targetAborted = true; };
    this.messages.addEventListener('pointerdown', abortTarget, { passive: true });
    this.messages.addEventListener('wheel', abortTarget, { passive: true });

    this.element = h('section', { class: 'conversation' },
      h('header', { class: 'topbar' },
        h('button', { class: 'back', 'aria-label': t('Back'), onclick: () => { location.hash = '#/'; } }, '‹'),
        h('div', { class: 'topbar-titles' }, this.title, this.project), this.badge,
        h('button', { class: 'conversation-actions-button', 'aria-label': t('Conversation Actions'), onclick: () => openConversationActions(this.store, this.connection, this.conversationID, (error) => this.composer.showError(error)) }, icon('more', 20))),
      this.messagesWrap, this.planbar, this.runbar, this.queuebar, this.questionSlot, this.composer.element, this.quoteButton);
    this.updateSummary();
    this.updateRun();
    if (!isMarkdownReady()) {
      loadMarkdown().then(() => { if (this.store.open && this.element.isConnected) this.redrawAll(); });
    }
  }

  dispose() {
    this.targetAborted = true;
    document.removeEventListener('selectionchange', this.selectionListener);
  }

  updateSelection() {
    const selection = window.getSelection();
    if (!this.element?.isConnected || !selection || selection.isCollapsed || selection.rangeCount !== 1) {
      this.quoteButton.hidden = true; return;
    }
    const range = selection.getRangeAt(0);
    const elementFor = (node) => node.nodeType === Node.ELEMENT_NODE ? node : node.parentElement;
    const start = elementFor(range.startContainer)?.closest('.msg-assistant .markdown');
    const end = elementFor(range.endContainer)?.closest('.msg-assistant .markdown');
    const text = selection.toString();
    if (!start || start !== end || !this.messages.contains(start) || !text.trim() ||
        [...start.querySelectorAll('.gen-ui, button')].some((node) => range.intersectsNode(node))) {
      this.quoteButton.hidden = true; return;
    }
    const rect = range.getBoundingClientRect();
    this.selectedQuote = text;
    this.quoteButton.hidden = false;
    this.quoteButton.style.left = `${Math.max(8, Math.min(window.innerWidth - 88, rect.left + rect.width / 2 - 36))}px`;
    this.quoteButton.style.top = `${Math.max(8, Math.min(window.innerHeight - 48, rect.top - 48))}px`;
  }

  quote() {
    this.composer.input.value = appendQuote(this.composer.input.value, this.selectedQuote || '');
    this.composer.input.dispatchEvent(new Event('input', { bubbles: true }));
    this.quoteButton.hidden = true;
    window.getSelection()?.removeAllRanges();
    this.composer.input.focus();
    const end = this.composer.input.value.length;
    this.composer.input.setSelectionRange(end, end);
  }

  /// The transcript in the Mac's entries, folding the turn the run works on.
  group(messages = this.store.open.messages) {
    return groupTranscript(messages, { runActive: isActive(this.store.open && this.store.open.runState), frozen: this.frozen });
  }

  /// While the reader is away from the bottom the last turn's fold stays where it was, so what
  /// they read does not move into it; back at the bottom it folds as usual again.
  updateFreeze() {
    if (!this.store.open) return;
    const away = !this.nearBottom();
    if (away && !this.frozen) {
      this.frozen = currentFold(this.group());
    } else if (!away && this.frozen) {
      this.frozen = null;
      this.redrawLastTurn();
    }
  }

  redrawLastTurn() {
    if (!this.store.open) return;
    this.keepBottom(() => {
      const entries = this.group();
      const last = entries[entries.length - 1];
      if (last && last.kind === 'turn') this.entryElement(last.key)?.replaceWith(renderEntry(last, this.ui));
    });
  }

  /// Every entry again, keeping the reader's place (used once markdown-it has loaded).
  redrawAll() {
    const fromBottom = this.messages.scrollHeight - this.messages.scrollTop;
    for (const entry of this.group()) {
      this.entryElement(entry.key)?.replaceWith(renderEntry(entry, this.ui));
    }
    this.setScrollTopProgrammatically(this.messages.scrollHeight - fromBottom);
    this.updateScrollBottomButton();
  }

  entryElement(key) {
    return this.messages.querySelector(`[data-entry="${CSS.escape(key)}"]`);
  }

  /// The Compact lines: each finished one after the entry holding its message (as the Mac
  /// places them), and the running or failed one at the end.
  placeCompactions() {
    for (const line of this.messages.querySelectorAll('.compaction')) line.remove();
    const compactions = this.store.open?.compactions;
    if (!compactions) return;
    for (const finished of compactions.finished) {
      const entry = this.messages.querySelector(`[data-id="${CSS.escape(finished.afterMessageID)}"]`)?.closest('[data-entry]');
      // A message in a folded turn's unopened history is not drawn; its turn's element names it.
      const owner = entry || this.entryHolding(finished.afterMessageID);
      if (!owner) continue;
      let after = owner;
      while (after.nextElementSibling?.classList.contains('compaction')) after = after.nextElementSibling;
      after.after(finishedCompactionLine(finished));
    }
    if (compactions.current) this.messages.append(currentCompactionLine(compactions.current));
  }

  entryHolding(messageID) {
    const entry = this.group().find((e) => entryIDs(e).includes(messageID));
    return entry ? this.entryElement(entry.key) : null;
  }

  onCompactions() {
    this.keepBottom(() => this.placeCompactions());
  }

  nearBottom() {
    const m = this.messages;
    return m.scrollHeight - m.scrollTop - m.clientHeight < BOTTOM_THRESHOLD_PX;
  }

  updateScrollBottomButton() {
    if (!this.scrollBottomButton) return;
    const m = this.messages;
    const overflow = m.scrollHeight > m.clientHeight + BOTTOM_THRESHOLD_PX;
    this.scrollBottomButton.hidden = !overflow || this.nearBottom();
  }

  locateTargetMessage() {
    if (!this.targetMessageID || this.targetAborted || !this.store.open) return;
    const targetID = this.targetMessageID;
    const hasMessage = this.store.open.messages.some((m) => m.id === targetID);
    if (hasMessage) {
      let node = this.messages.querySelector(`[data-id="${CSS.escape(targetID)}"]`);
      if (!node) {
        const entry = this.group().find((e) => entryIDs(e).includes(targetID));
        if (entry?.folded) {
          this.ui.openHistory.add(entry.key);
          this.entryElement(entry.key)?.replaceWith(renderEntry(entry, this.ui));
          node = this.messages.querySelector(`[data-id="${CSS.escape(targetID)}"]`);
        }
      }
      if (node) {
        node.scrollIntoView({ block: 'center' });
        node.classList.add('search-target');
        setTimeout(() => node.classList.remove('search-target'), TARGET_HIGHLIGHT_MS);
        this.updateFreeze();
        this.updateScrollBottomButton();
      }
      this.targetMessageID = null;
      return;
    }
    if (this.store.open.hasEarlier && this.targetLoadPages < MAX_TARGET_LOAD_PAGES) {
      this.targetLoadPages += 1;
      this.loadEarlier();
      return;
    }
    this.targetMessageID = null;
  }

  setScrollTopProgrammatically(value) {
    this.suppressScrollLoad = true;
    this.messages.scrollTop = value;
    requestAnimationFrame(() => { this.suppressScrollLoad = false; });
  }

  keepBottom(update) {
    const stick = this.nearBottom();
    update();
    if (stick) this.setScrollTopProgrammatically(this.messages.scrollHeight);
  }

  // Store events -------------------------------------------------------------

  onSnapshot() {
    const open = this.store.open;
    this.pendingMessages.clear();
    this.loadingEarlier = false;
    this.frozen = null;
    clear(this.messages);
    this.earlier.hidden = !open.hasEarlier;
    this.earlier.textContent = t('Load Earlier Messages');
    this.messages.append(this.earlier);
    if (!open.messages.length) this.messages.append(h('div', { class: 'empty' }, t('No messages yet')));
    const fragment = document.createDocumentFragment();
    for (const entry of this.group(open.messages)) fragment.append(renderEntry(entry, this.ui));
    this.messages.append(fragment);
    this.placeCompactions();
    this.setScrollTopProgrammatically(this.messages.scrollHeight);
    this.updateSummary();
    this.updateRun();
    this.updateScrollBottomButton();
    if (this.targetMessageID) this.locateTargetMessage();
    else this.loadEarlierToFillViewport();
  }

  /// Older messages go above the ones on screen without moving what the reader is looking at.
  /// The page's last turn may continue the first one on screen; it then replaces that turn.
  onEarlier(messages) {
    this.loadingEarlier = false;
    const fromBottom = this.messages.scrollHeight - this.messages.scrollTop;
    const added = new Set(messages.map((m) => m.id));
    const entries = this.group().filter((e) => entryIDs(e).some((id) => added.has(id)));
    const last = entries[entries.length - 1];
    for (const id of last ? entryIDs(last) : []) if (!added.has(id)) this.entryElement(id)?.remove();
    const fragment = document.createDocumentFragment();
    for (const entry of entries) fragment.append(renderEntry(entry, this.ui));
    this.earlier.after(fragment);
    this.placeCompactions();
    this.earlier.hidden = !this.store.open.hasEarlier;
    this.earlier.textContent = t('Load Earlier Messages');
    this.setScrollTopProgrammatically(this.messages.scrollHeight - fromBottom);
    this.updateScrollBottomButton();
    if (this.targetMessageID) this.locateTargetMessage();
    else this.loadEarlierToFillViewport(); // one page may not fill the screen
  }

  loadEarlierToFillViewport() {
    if (shouldFillViewport(this.messages)) this.loadEarlier();
  }

  loadEarlierIfNearTop() {
    if (shouldPreloadOnScroll({ scrollTop: this.messages.scrollTop, suppressScrollLoad: this.suppressScrollLoad })) {
      this.loadEarlier();
    }
  }

  async loadEarlier() {
    const open = this.store.open;
    if (this.loadingEarlier || !open || !open.hasEarlier || !open.messages.length || !this.connection.isLive) return;
    this.loadingEarlier = true;
    this.earlier.textContent = t('Loading…');
    const result = await this.connection.request('conversation.loadEarlier', {
      conversationID: this.conversationID,
      beforeMessageID: open.messages[0].id,
    });
    if (!result.ok) {
      this.loadingEarlier = false;
      this.earlier.textContent = t('Load Earlier Messages');
    }
  }

  /// Streaming sends whole messages up to ten times a second; each is drawn once per frame at most.
  onMessage(message) {
    const first = this.pendingMessages.size === 0;
    this.pendingMessages.set(message.id, message);
    if (first) requestAnimationFrame(() => this.drawPendingMessages());
  }

  /// Upserts change messages on screen or add them at the end (anything else arrives as a
  /// snapshot). A turn still at work is updated message by message; one that folds or unfolds
  /// is drawn again whole.
  drawPendingMessages() {
    const pending = this.pendingMessages;
    this.pendingMessages = new Map();
    if (!pending.size || !this.store.open) return;
    this.keepBottom(() => {
      for (const entry of this.group()) {
        const touched = entry.messages.filter((m) => pending.has(m.id));
        if (!touched.length) continue;
        const existing = this.entryElement(entry.key);
        if (!existing) {
          this.messages.querySelector('.empty')?.remove();
          const trailing = this.messages.querySelector('.compaction.running, .compaction.failed');
          const element = renderEntry(entry, this.ui);
          if (trailing) trailing.before(element); else this.messages.append(element);
        } else if (entry.kind === 'turn' && !entry.folded && existing.dataset.folded === 'false') {
          for (const message of touched) {
            const element = renderMessage(message, this.ui);
            const old = existing.querySelector(`[data-id="${CSS.escape(message.id)}"]`);
            if (old) old.replaceWith(element); else existing.append(element);
          }
        } else {
          existing.replaceWith(renderEntry(entry, this.ui));
        }
      }
    });
    this.updateScrollBottomButton();
  }

  updateSummary() {
    const summary = this.store.summary(this.conversationID);
    if (!summary) return;
    this.title.textContent = summary.title || t('Untitled');
    // Project changes from either client are reflected in the heading.
    const project = summary.projectID ? this.store.project(summary.projectID) : null;
    this.project.hidden = !project;
    this.project.textContent = project ? project.name : '';
    const badge = runBadge(summary.run);
    this.badge.replaceChildren(...(badge ? [badge] : []));
  }

  updateRun() {
    const runState = this.store.open && this.store.open.conversation.id === this.conversationID ? this.store.open.runState : null;
    const active = isActive(runState);
    const run = runState && runState.run;
    // The run starting or ending changes how its turn folds.
    if (this.wasActive !== null && this.wasActive !== active) this.redrawLastTurn();
    this.wasActive = active;

    clear(this.planbar);
    const planItems = active && runState?.planItems?.length ? runState.planItems : [];
    this.planbar.hidden = !planItems.length;
    if (planItems.length) {
      const done = planItems.filter((item) => item.status === 'completed').length;
      const mark = (status) => status === 'completed' ? '✓' : status === 'inProgress' ? '●' : '○';
      const planCard = h('details', { class: 'plan-card' },
        h('summary', {}, t('Plan'), ` (${done}/${planItems.length})`),
        h('div', { class: 'plan-items' },
          ...planItems.map((item) => h('div', { class: `plan-item ${item.status}` },
            h('span', { class: 'plan-mark', 'aria-hidden': 'true' }, mark(item.status)),
            h('span', { class: 'plan-step' }, item.step)))));
      planCard.open = this.planOpen;
      planCard.addEventListener('toggle', () => { this.planOpen = planCard.open; });
      this.planbar.append(planCard);
    }

    clear(this.runbar);
    this.runbar.hidden = !active;
    if (active) {
      const paused = run.status === 'paused';
      const label = paused ? t('Paused') : run.isPausing ? t('Pausing at the next safe point…') : (run.statusText || t('Running'));
      const pauseButton = paused || run.isPausing
        ? h('button', { class: 'small', onclick: () => this.command('run.resume') }, paused ? t('Resume') : t('Cancel Pause'))
        : h('button', { class: 'small', onclick: () => this.command('run.pause') }, t('Pause'));
      this.runbar.append(
        h('span', { class: 'status' }, runBadge(paused ? 'paused' : run.isPausing ? 'pausing' : 'running'), label),
        pauseButton,
        h('button', { class: 'small danger', onclick: () => this.command('run.stop') }, t('Stop')));
    }

    clear(this.queuebar);
    const queued = runState ? runState.queuedCount : 0;
    this.queuebar.hidden = queued === 0;
    if (queued > 0) {
      const preview = runState.queuedPreview ? h('span', { class: 'queue-preview' }, ` · “${runState.queuedPreview}”`) : null;
      this.queuebar.append(h('span', { class: 'status' }, runState.queueHeld ? t('%lld queued (paused after stop/error)', queued) : t('%lld queued for after the current run', queued), preview));
      if (runState.queueHeld || !active) {
        this.queuebar.append(
          h('button', { class: 'small', onclick: () => this.command('queue.resume') }, runState.queueHeld ? t('Resume Queue') : t('Run Queue')),
          h('button', { class: 'small', onclick: () => this.command('queue.clear') }, t('Clear')));
      }
    }
    this.composer.render();
  }

  onConnection() {
    this.composer.render();
  }

  // Commands -----------------------------------------------------------------

  async command(type) {
    const result = await this.connection.request(type, { conversationID: this.conversationID });
    this.composer.showError(result.ok ? null : result.error);
  }
}

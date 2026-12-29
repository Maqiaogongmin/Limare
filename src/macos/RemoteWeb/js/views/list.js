import { h, clear, icon, relativeTime } from '../dom.js';
import { Composer } from './composer.js';
import { t } from '../i18n.js';

const GROUP_PREVIEW = 6; // conversations shown per project before "Show All"
const NO_PROJECT = 'none';
const COLLAPSED_GROUPS_KEY = 'limare.collapsedGroups';
const expandedGroups = new Set(); // which groups the reader opened, kept across redraws

function loadCollapsedGroups() {
  try {
    const raw = localStorage.getItem(COLLAPSED_GROUPS_KEY);
    const parsed = raw ? JSON.parse(raw) : [];
    return new Set(Array.isArray(parsed) ? parsed : []);
  } catch {
    return new Set();
  }
}

function saveCollapsedGroups(groups) {
  try {
    localStorage.setItem(COLLAPSED_GROUPS_KEY, JSON.stringify([...groups]));
  } catch {
    // Ignore storage failures (private mode / non-browser tests).
  }
}

const collapsedGroups = loadCollapsedGroups();

export function runBadge(run) {
  if (!run) return null;
  const label = { running: t('Running'), pausing: t('Pausing…'), paused: t('Paused') }[run] || run;
  return h('span', { class: `badge ${run}` }, h('span', { class: 'dot' }), label);
}

function highlighted(text, tokens) {
  if (!text || !tokens?.length) return [text || ''];
  const lowered = text.toLowerCase();
  if (lowered.length !== text.length) return [text];
  const needles = tokens.map((tok) => tok.toLowerCase()).filter(Boolean);
  if (!needles.length) return [text];
  const nodes = [];
  let pos = 0;
  while (pos < text.length) {
    let bestStart = -1;
    let bestLen = 0;
    for (const needle of needles) {
      const idx = lowered.indexOf(needle, pos);
      if (idx !== -1 && (bestStart === -1 || idx < bestStart || (idx === bestStart && needle.length > bestLen))) {
        bestStart = idx;
        bestLen = needle.length;
      }
    }
    if (bestStart === -1) {
      nodes.push(text.slice(pos));
      break;
    }
    if (bestStart > pos) nodes.push(text.slice(pos, bestStart));
    nodes.push(h('mark', { class: 'search-mark' }, text.slice(bestStart, bestStart + bestLen)));
    pos = bestStart + bestLen;
  }
  return nodes;
}

function row(c, searchHit = null, searchTokens = []) {
  const title = c.title || t('Untitled');
  const titleNodes = searchHit ? highlighted(title, searchTokens) : [title];
  const head = h('div', { class: 'conv-head' },
    h('span', { class: `conv-title${c.isUnread ? ' unread' : ''}` }, ...titleNodes),
    c.isUnread ? h('span', { class: 'unread-dot', 'aria-label': t('Unread'), title: t('Unread') }) : null,
    c.hasPendingApproval ? h('span', { class: 'badge approval' }, t('Needs approval')) : null,
    c.hasPendingQuestion ? h('span', { class: 'badge question' }, t('Needs an answer')) : null,
    runBadge(c.run),
    searchHit && searchHit.matchCount > 1 ? h('span', { class: 'conv-count' }, String(searchHit.matchCount)) : null,
    h('span', { class: 'conv-time' }, c.isPinned ? t('Pinned') : relativeTime(c.updatedAt)));
  const snippet = searchHit?.snippet
    ? h('div', { class: 'conv-snippet' }, ...highlighted(searchHit.snippet, searchTokens))
    : null;
  return h('button', {
    class: snippet ? 'conv conv-with-snippet' : 'conv',
    onclick: () => {
      location.hash = searchHit?.matchedMessageID ? `#/c/${c.id}?msg=${searchHit.matchedMessageID}` : `#/c/${c.id}`;
    },
  }, snippet ? h('div', { class: 'conv-main' }, head, snippet) : head);
}

/// The conversation list, grouped by project as in the Mac sidebar, with a composer for new
/// conversations underneath. The `+` on a group starts the new conversation in that project.
export class ListView {
  constructor({ store, connection }) {
    this.store = store;
    this.connection = connection;
    this.archiveMode = false;
    this.queries = { active: '', archive: '' };
    this.remoteSearch = { active: null, archive: null };
    this.searchSeq = 0;
    this.searchTimer = null;
    this.archiveError = null;
    this.restoring = new Set();
    this.composer = new Composer({ store, connection });
    this.search = h('input', { type: 'search', placeholder: t('Search'), 'aria-label': t('Search'), autocomplete: 'off' });
    this.search.addEventListener('input', () => {
      const key = this.archiveMode ? 'archive' : 'active';
      this.queries[key] = this.search.value;
      if (!this.search.value.trim()) {
        clearTimeout(this.searchTimer);
        this.remoteSearch[key] = null;
      } else {
        this.scheduleSearch(100);
      }
      this.renderGroups();
    });
    this.heading = h('h1', {}, 'Limare');
    this.modeButton = h('button', { class: 'list-mode-button', onclick: () => { location.hash = this.archiveMode ? '#/' : '#/archive'; } });
    this.groups = h('div', { class: 'groups' });
    this.list = h('div', { class: 'list' }, this.groups);
    this.element = h('section', { class: 'conversation' },
      h('header', { class: 'topbar' }, this.heading, this.modeButton),
      h('div', { class: 'list-search' }, icon('search', 18), this.search),
      this.list, this.composer.element);
    this.setMode(false);
  }

  setMode(archiveMode) {
    this.archiveMode = archiveMode;
    this.heading.textContent = archiveMode ? t('Archived Conversations') : 'Limare';
    this.modeButton.textContent = archiveMode ? t('Back') : t('Archived');
    this.search.value = this.queries[archiveMode ? 'archive' : 'active'];
    this.composer.element.hidden = archiveMode;
    this.renderGroups();
    if (archiveMode && this.connection.isLive && !this.store.archivedLoaded) this.loadArchive();
    if (this.search.value.trim()) this.scheduleSearch(0);
  }

  async loadArchive() {
    this.archiveError = null;
    const result = await this.connection.request('archive.list');
    if (!result.ok) this.archiveError = result.error;
    if (this.archiveMode) this.renderGroups();
  }

  onHello() {
    if (this.archiveMode) this.loadArchive();
    if (this.search.value.trim()) this.scheduleSearch(0);
  }

  onDataChanged() {
    this.renderGroups();
    if (this.search.value.trim()) this.scheduleSearch(120);
  }

  scheduleSearch(delayMs) {
    clearTimeout(this.searchTimer);
    const modeKey = this.archiveMode ? 'archive' : 'active';
    const includeArchived = this.archiveMode;
    const query = this.search.value.trim();
    if (!query || !this.connection.isLive) return;
    const seq = ++this.searchSeq;
    const run = async () => {
      const result = await this.connection.request('conversations.search', { query, includeArchived });
      if (seq !== this.searchSeq || !result.ok || !result.search) return;
      this.remoteSearch[modeKey] = result.search;
      if ((this.archiveMode ? 'archive' : 'active') === modeKey && this.search.value.trim() === query) {
        this.renderGroups();
      }
    };
    if (delayMs > 0) this.searchTimer = setTimeout(run, delayMs);
    else run();
  }

  async restore(id) {
    if (this.restoring.has(id)) return;
    this.restoring.add(id);
    this.renderGroups();
    const result = await this.connection.request('archive.restore', { conversationID: id });
    this.restoring.delete(id);
    if (result.ok) location.hash = `#/c/${id}`;
    else { this.archiveError = result.error; this.renderGroups(); }
  }

  renderGroups() {
    const scroll = this.list.scrollTop;
    clear(this.groups);
    if (!this.store.listLoaded) {
      this.groups.append(h('div', { class: 'empty' }, t('Loading conversations…')));
      return;
    }
    if (this.archiveMode) {
      if (this.archiveError) {
        this.groups.append(h('div', { class: 'empty' }, t('Could not load archived conversations.'),
          h('button', { class: 'small', onclick: () => this.loadArchive() }, t('Retry'))));
      } else if (!this.store.archivedLoaded) {
        this.groups.append(h('div', { class: 'empty' }, t('Loading…')));
      } else {
        const rawQuery = this.search.value.trim();
        const query = rawQuery.toLocaleLowerCase();
        const remote = rawQuery && this.remoteSearch.archive?.query === rawQuery ? this.remoteSearch.archive : null;
        let entries;
        if (remote) {
          const byID = new Map(this.store.archived.map((c) => [c.id, c]));
          entries = remote.hits
            .map((hit) => ({ conv: byID.get(hit.conversationID), hit }))
            .filter((entry) => entry.conv);
        } else {
          entries = this.store.archived
            .filter((c) => !query || (c.title || t('Untitled')).toLocaleLowerCase().includes(query) || (c.projectName || '').toLocaleLowerCase().includes(query))
            .map((conv) => ({ conv, hit: null }));
        }
        const tokens = remote?.tokens || (rawQuery ? rawQuery.split(/\s+/).filter(Boolean) : []);
        if (!entries.length) {
          this.groups.append(h('div', { class: 'empty' }, query ? t('No results for "%@"', rawQuery) : t('No Archived Conversations')));
        }
        for (const { conv: c, hit } of entries) {
          const title = c.title || t('Untitled');
          this.groups.append(h('div', { class: 'archived-row' },
            h('div', { class: 'archived-info' },
              h('div', { class: 'archived-title' }, ...(query ? highlighted(title, tokens) : [title])),
              h('div', { class: 'archived-detail' }, [c.projectName || t('No Project'), relativeTime(c.archivedAt)].join(' · ')),
              hit?.snippet ? h('div', { class: 'archived-snippet' }, ...highlighted(hit.snippet, tokens)) : null),
            h('button', { class: 'small', disabled: this.restoring.has(c.id) || !this.connection.isLive, onclick: () => this.restore(c.id) }, t('Restore'))));
        }
      }
      this.list.scrollTop = scroll;
      return;
    }
    const rawQuery = this.search.value.trim();
    const query = rawQuery.toLocaleLowerCase();
    if (query) {
      const remote = this.remoteSearch.active?.query === rawQuery ? this.remoteSearch.active : null;
      const tokens = remote?.tokens || rawQuery.split(/\s+/).filter(Boolean);
      const matchingProjects = remote
        ? remote.projectIDs.map((id) => this.store.project(id)).filter(Boolean)
        : this.store.projects.filter((p) => p.name.toLocaleLowerCase().includes(query));
      const matchingConversations = remote
        ? remote.hits
          .map((hit) => ({ conv: this.store.conversations.get(hit.conversationID), hit }))
          .filter((entry) => entry.conv)
        : this.store.sortedConversations()
          .filter((c) => (c.title || t('Untitled')).toLocaleLowerCase().includes(query))
          .map((conv) => ({ conv, hit: { conversationID: conv.id, matchedTitle: true, matchedMessageID: null, snippet: null, matchCount: 0 } }));
      if (!matchingProjects.length && !matchingConversations.length) {
        this.groups.append(h('div', { class: 'empty' }, t('No results for "%@"', rawQuery)));
      }
      if (matchingProjects.length) {
        this.groups.append(h('div', { class: 'groups-title' }, t('Projects')));
        for (const project of matchingProjects) {
          this.groups.append(this.group(project.id, project.name, 'folder', this.store.sortedConversations().filter((c) => c.projectID === project.id)));
        }
      }
      if (matchingConversations.length) {
        this.groups.append(h('div', { class: 'groups-title' }, t('Conversations')));
        this.groups.append(...matchingConversations.map(({ conv, hit }) => row(conv, hit, tokens)));
      }
      this.list.scrollTop = 0;
      return;
    }
    const byProject = new Map(this.store.projects.map((p) => [p.id, []]));
    const loose = [];
    for (const c of this.store.sortedConversations()) {
      (c.projectID && byProject.has(c.projectID) ? byProject.get(c.projectID) : loose).push(c);
    }
    const pinnedProjects = this.store.projects.filter((p) => p.isPinned);
    const unpinnedProjects = this.store.projects.filter((p) => !p.isPinned);
    const pinnedLoose = loose.filter((c) => c.isPinned);
    const unpinnedLoose = loose.filter((c) => !c.isPinned);
    if (pinnedProjects.length || pinnedLoose.length) {
      this.groups.append(h('div', { class: 'groups-title' }, t('Pinned')));
      for (const project of pinnedProjects) {
        this.groups.append(this.group(project.id, project.name, 'folder', byProject.get(project.id)));
      }
      for (const conv of pinnedLoose) {
        this.groups.append(row(conv));
      }
    }
    this.groups.append(h('div', { class: 'groups-title' }, t('Projects')));
    for (const project of unpinnedProjects) {
      this.groups.append(this.group(project.id, project.name, 'folder', byProject.get(project.id)));
    }
    this.groups.append(this.group(NO_PROJECT, t('No Project'), 'inbox', unpinnedLoose));
    this.list.scrollTop = scroll;
  }

  group(key, name, glyph, conversations) {
    const collapsed = collapsedGroups.has(key);
    const expanded = expandedGroups.has(key);
    const shown = expanded ? conversations : conversations.slice(0, GROUP_PREVIEW);
    const toggle = () => {
      if (collapsed) collapsedGroups.delete(key); else collapsedGroups.add(key);
      saveCollapsedGroups(collapsedGroups);
      this.renderGroups();
    };
    const start = () => {
      this.composer.setProject(key === NO_PROJECT ? null : key);
      this.composer.focus();
    };
    return h('div', { class: collapsed ? 'group collapsed' : 'group', dataset: { groupKey: key } },
      h('div', { class: 'group-head' },
        h('button', {
          type: 'button',
          class: 'group-toggle',
          'aria-expanded': String(!collapsed),
          onclick: toggle,
        },
          h('span', { class: 'group-chevron' }, icon('chevron', 14)),
          icon(glyph, 18),
          h('span', { class: 'group-name' }, name)),
        h('button', { type: 'button', class: 'group-add', 'aria-label': t('New Conversation in %@', name), onclick: start }, icon('plus', 18))),
      ...(collapsed ? [] : (shown.length ? shown.map((c) => row(c)) : [h('div', { class: 'group-empty' }, t('No conversations yet'))])),
      !collapsed && conversations.length > GROUP_PREVIEW
        ? h('button', {
          type: 'button',
          class: 'group-more',
          onclick: () => {
            if (expanded) expandedGroups.delete(key); else expandedGroups.add(key);
            this.renderGroups();
          },
        }, expanded ? t('Show Less') : t('Show All (%lld)', conversations.length))
        : null);
  }
}

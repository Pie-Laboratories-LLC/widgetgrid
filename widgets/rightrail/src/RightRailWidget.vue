<template>
  <aside v-show="!hidden" class="widget widget-rightrail" :class="{ 'rail-collapsed': collapsed }">
    <a
      v-for="item in items"
      :key="item.key"
      :href="item.url"
      class="rail-item"
      target="_blank"
      rel="noopener noreferrer"
    >
      <svg viewBox="0 0 24 24" class="rail-icon" :style="{ fill: `#${item.hex}` }" aria-hidden="true">
        <path :d="item.path" />
      </svg>
      <span class="rail-label">{{ item.label }}</span>
    </a>
  </aside>
</template>

<script>
// Brand icon path data + colors from the `simple-icons` package (CC0),
// copied in directly rather than depending on the whole package at
// runtime -- a few small path strings don't need an asset pipeline.
const ICONS = [
  {
    // (first: Pie Laboratories on Patreon -- its link known already, so
    // shown even before the DB content gives one)
    key: 'patreon',
    label: 'Patreon',
    hex: '000000',
    url: 'https://www.patreon.com/cw/PieLaboratoriesLLC',
    path: 'M22.957 7.21c-.004-3.064-2.391-5.576-5.191-6.482-3.478-1.125-8.064-.962-11.384.604C2.357 3.231 1.093 7.391 1.046 11.54c-.039 3.411.302 12.396 5.369 12.46 3.765.047 4.326-4.804 6.068-7.141 1.24-1.662 2.836-2.132 4.801-2.618 3.376-.836 5.678-3.501 5.673-7.031Z',
  },
  {
    key: 'youtube',
    label: 'YouTube',
    hex: 'FF0000',
    path: 'M23.498 6.186a3.016 3.016 0 0 0-2.122-2.136C19.505 3.545 12 3.545 12 3.545s-7.505 0-9.377.505A3.017 3.017 0 0 0 .502 6.186C0 8.07 0 12 0 12s0 3.93.502 5.814a3.016 3.016 0 0 0 2.122 2.136c1.871.505 9.376.505 9.376.505s7.505 0 9.377-.505a3.015 3.015 0 0 0 2.122-2.136C24 15.93 24 12 24 12s0-3.93-.502-5.814zM9.545 15.568V8.432L15.818 12l-6.273 3.568z',
  },
  {
    key: 'bluesky',
    label: 'Bluesky',
    hex: '1185FE',
    path: 'M5.202 2.857C7.954 4.922 10.913 9.11 12 11.358c1.087-2.247 4.046-6.436 6.798-8.501C20.783 1.366 24 .213 24 3.883c0 .732-.42 6.156-.667 7.037-.856 3.061-3.978 3.842-6.755 3.37 4.854.826 6.089 3.562 3.422 6.299-5.065 5.196-7.28-1.304-7.847-2.97-.104-.305-.152-.448-.153-.327 0-.121-.05.022-.153.327-.568 1.666-2.782 8.166-7.847 2.97-2.667-2.737-1.432-5.473 3.422-6.3-2.777.473-5.899-.308-6.755-3.369C.42 10.04 0 4.615 0 3.883c0-3.67 3.217-2.517 5.202-1.026',
  },
  {
    key: 'github',
    label: 'GitHub',
    hex: '181717',
    path: 'M12 .297c-6.63 0-12 5.373-12 12 0 5.303 3.438 9.8 8.205 11.385.6.113.82-.258.82-.577 0-.285-.01-1.04-.015-2.04-3.338.724-4.042-1.61-4.042-1.61C4.422 18.07 3.633 17.7 3.633 17.7c-1.087-.744.084-.729.084-.729 1.205.084 1.838 1.236 1.838 1.236 1.07 1.835 2.809 1.305 3.495.998.108-.776.417-1.305.76-1.605-2.665-.3-5.466-1.332-5.466-5.93 0-1.31.465-2.38 1.235-3.22-.135-.303-.54-1.523.105-3.176 0 0 1.005-.322 3.3 1.23.96-.267 1.98-.399 3-.405 1.02.006 2.04.138 3 .405 2.28-1.552 3.285-1.23 3.285-1.23.645 1.653.24 2.873.12 3.176.765.84 1.23 1.91 1.23 3.22 0 4.61-2.805 5.625-5.475 5.92.42.36.81 1.096.81 2.22 0 1.606-.015 2.896-.015 3.286 0 .315.21.69.825.57C20.565 22.092 24 17.592 24 12.297c0-6.627-5.373-12-12-12',
  },
  {
    key: 'nuget',
    label: 'NuGet.org',
    hex: '004880',
    path: 'M1.998.342a1.997 1.997 0 1 0 0 3.995 1.997 1.997 0 0 0 0-3.995zm9.18 4.34a6.156 6.156 0 0 0-6.153 6.155v6.667c0 3.4 2.756 6.154 6.154 6.154h6.667c3.4 0 6.154-2.755 6.154-6.154v-6.667a6.154 6.154 0 0 0-6.154-6.155zm-1.477 2.8a2.496 2.496 0 1 1 0 4.993 2.496 2.496 0 0 1 0-4.993zm7.968 6.16a3.996 3.996 0 1 1-.002 7.992 3.996 3.996 0 0 1 .002-7.992z',
  },
];

import { currentSiteRoute, viewChrome } from '@widgetgrid/site-routes';

export default {
  name: 'RightRailWidget',
  props: {
    data: { type: Object, required: true },
    title: { type: String, default: '' },
  },
  data() {
    // Starting state from the address bar: on a deep link (e.g. a
    // bookmarked game) MainWidget.vue may have announced the view before
    // this widget mounted. Its events keep it in step from then on.
    const chrome = viewChrome(currentSiteRoute().view);
    return { collapsed: chrome.topbar === 'collapsed', hidden: chrome.railHidden };
  },
  computed: {
    // data.links.<key> lets the real destination URLs be set later via the
    // widget's DB content without a widget rebuild -- '#' until then.
    items() {
      const links = this.data?.links ?? {};
      return ICONS.map((icon) => ({ ...icon, url: links[icon.key] || icon.url || '#' }));
    },
  },
  created() {
    // MainWidget.vue's own scroll container is what actually knows this --
    // see its comment for why this is a window event, not a shared store.
    window.addEventListener('widgetgrid:scroll', this.onScroll);
    // Same idea for which views hide the rail entirely (the games) --
    // see viewChrome() in @widgetgrid/site-routes.
    window.addEventListener('widgetgrid:rail', this.onRail);
  },
  beforeUnmount() {
    window.removeEventListener('widgetgrid:scroll', this.onScroll);
    window.removeEventListener('widgetgrid:rail', this.onRail);
  },
  methods: {
    onRail(event) {
      this.hidden = event.detail.hidden;
    },
    onScroll(event) {
      this.collapsed = event.detail.collapsed;
    },
  },
};
</script>

<style scoped>
.widget-rightrail {
  position: fixed;
  top: 255px;
  right: 0;
  bottom: 0;
  z-index: 10;
  /* clamp(), not a hard breakpoint -- scales continuously with viewport
     width instead of jumping at one fixed device size, since a narrow
     phone and a slightly-wider one both need less of this than desktop
     does, not just "mobile vs. not". */
  width: clamp(88px, 20vw, 160px);
  padding: clamp(10px, 4vw, 20px) clamp(10px, 4vw, 20px) 0 clamp(10px, 4vw, 20px);
  display: flex;
  flex-direction: column;
  align-items: center;
  gap: clamp(14px, 3vw, 28px);
  background: #fff;
  transition: top 0.25s ease;
}

.widget-rightrail.rail-collapsed {
  top: 64px;
}

/* Kept in sync with TopBarWidget.vue's own identical breakpoint -- this
   rail sits directly below the topbar (top: 255px above matches its
   uncollapsed height), so when that shrinks to 128px on mobile, this has
   to follow or a gap/overlap opens up between them. The collapsed height
   (64px) is unchanged on mobile, so rail-collapsed's own top needs no
   override here. */
@media (max-width: 640px) {
  .widget-rightrail {
    top: 128px;
  }
}

.rail-item {
  display: flex;
  flex-direction: column;
  align-items: center;
  gap: 6px;
  text-decoration: none;
  color: inherit;
}

.rail-icon {
  width: 32px;
  height: 32px;
}

.rail-label {
  font-size: 0.8rem;
}
</style>

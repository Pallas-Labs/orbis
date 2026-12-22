import { useSyncExternalStore } from "react";

const subscribe = (changed: () => void) => {
  const view = window.visualViewport;
  view?.addEventListener("resize", changed);
  view?.addEventListener("scroll", changed);

  return () => {
    view?.removeEventListener("resize", changed);
    view?.removeEventListener("scroll", changed);
  };
};

const read = () => {
  const view = window.visualViewport;

  // Zoomed in, the visible part is small because the person asked for it.
  return view === null ||
    view.scale !== 1 ||
    view.height > document.documentElement.clientHeight - 1
    ? null
    : `${view.offsetTop} ${view.height}`;
};

/**
 * The part of the window that a phone's keyboard leaves free, or null when it covers nothing. An
 * iPhone lays the keyboard over the page, so no CSS unit gets smaller there.
 */
export const useVisibleArea = () => {
  const area = useSyncExternalStore(subscribe, read, () => null);

  if (area === null) {
    return null;
  }

  const [top = 0, height = 0] = area.split(" ").map(Number);

  return { height, top };
};

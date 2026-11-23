/**
 * Catalog wall filters. Once the motion layer is loaded, icons glide to their new places
 * (GSAP Flip); before that, or with reduced motion, the wall simply re-flows.
 */
export function setupWall(getMotion) {
  const wall = document.querySelector('[data-wall]');
  const chips = [...document.querySelectorAll('[data-filter]')];
  if (!wall || !chips.length) return;
  const items = [...wall.children];

  // Phones: three or four rows, then «Показать все» (the cap is CSS, only under 760px).
  const more = document.querySelector('[data-wall-more]');
  const CAP = 12;
  const updateMore = () => {
    if (!more) return;
    const shown = items.filter((item) => !item.hidden).length;
    more.hidden = !wall.classList.contains('is-capped') || shown <= CAP;
    more.textContent = `Показать все ${shown}`;
  };
  if (more) {
    wall.classList.add('is-capped');
    more.addEventListener('click', () => {
      wall.classList.remove('is-capped');
      updateMore();
      // Icons that were cut off get their scroll positions measured again.
      window.dispatchEvent(new Event('resize'));
    });
  }
  updateMore();

  chips.forEach((chip) => chip.addEventListener('click', () => {
    const group = chip.dataset.filter;
    chips.forEach((other) => other.setAttribute('aria-pressed', String(other === chip)));
    const motion = getMotion();
    const state = motion?.Flip.getState(items);
    items.forEach((item) => { item.hidden = group !== 'all' && item.dataset.group !== group; });
    updateMore();
    if (!motion) return;
    const { gsap, Flip } = motion;
    Flip.from(state, {
      duration: .7,
      ease: 'expo.out',
      onEnter: (entering) => gsap.fromTo(entering, { opacity: 0, scale: .7 }, { opacity: 1, scale: 1, duration: .5, ease: 'expo.out' }),
      onLeave: (leaving) => gsap.to(leaving, { opacity: 0, scale: .7, duration: .3 }),
    });
  }));
}

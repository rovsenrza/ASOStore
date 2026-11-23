/**
 * Phone dock with the chosen package: shows once the hero is gone, hides while the
 * packages block itself is on screen and at the end of the page (the closing call and the
 * footer have their own actions, and the dock would cover the footer's last lines), and
 * follows the selected term.
 */
export function setupDock() {
  const dock = document.querySelector('[data-dock]');
  const hero = document.querySelector('[data-hero]');
  const pricing = document.querySelector('#pricing');
  if (!dock || !hero || !pricing) return;
  dock.hidden = false;
  let pastHero = false;
  let onPricing = false;
  const atEnd = new Set();
  const update = () => dock.classList.toggle('is-away', !pastHero || onPricing || atEnd.size > 0);

  new IntersectionObserver(([entry]) => { pastHero = !entry.isIntersecting; update(); }).observe(hero);
  new IntersectionObserver(([entry]) => { onPricing = entry.isIntersecting; update(); }, { threshold: .15 }).observe(pricing);
  const endWatch = new IntersectionObserver((entries) => {
    entries.forEach((entry) => (entry.isIntersecting ? atEnd.add(entry.target) : atEnd.delete(entry.target)));
    update();
  });
  document.querySelectorAll('.closing, .site-footer').forEach((node) => endWatch.observe(node));
  update();

  document.addEventListener('plan-change', (event) => {
    const { term, total, buyUrl } = event.detail;
    dock.querySelector('[data-dock-term]').textContent = term;
    dock.querySelector('[data-dock-price]').textContent = `${total.toLocaleString('ru-RU')} ₽`;
    dock.querySelector('[data-dock-cta]').href = buyUrl;
  });
}

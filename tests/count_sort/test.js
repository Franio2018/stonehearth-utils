// count_sort on a fake item palette that keeps the real widget's contract:
// elements are added to their parent (category or palette) in array order on
// first add only, re-used later, and removed when filter() rejects them.
// usage: node test.js <count_sort.js>
'use strict';
const fs = require('fs');
const vm = require('vm');

// minimal element: a node with children, parent and a name
function El(name) { this.name = name; this.children = []; this.par = null; }
El.prototype.append = function (c) {
   const el = c instanceof Wrap ? c.el : c;
   if (el.par) el.par.children.splice(el.par.children.indexOf(el), 1);
   el.par = this; this.children.push(el); return this;
};
El.prototype.remove = function () { if (this.par) { this.par.children.splice(this.par.children.indexOf(this), 1); this.par = null; } };
function Wrap(el) { this.el = el; this.length = el ? 1 : 0; }
Wrap.prototype.parent = function () { return new Wrap(this.el.par); };
Wrap.prototype.append = function (c) { this.el.append(c); return this; };
Wrap.prototype.remove = function () { this.el.remove(); };

const ctx = { console, JSON, Object, Array, Math, String, parseInt, setTimeout: () => 0 };
ctx.window = ctx;
ctx.radiant = { each(o, fn) { Object.keys(o).forEach(k => fn(k, o[k])); } };
ctx.App = { tooltipHelper: { removeDynamicTooltip() {} } };
vm.createContext(ctx);
vm.runInContext(fs.readFileSync(process.argv[2], 'utf8'), ctx);

// the fake widget
function Palette(items) {
   this.options = { filter: () => true, skipCategories: false, sortField: 'display_name' };
   this.palette = new El('palette');
   this._itemElements = {}; this._categoryElements = {};
   this._itemArr = items.slice().sort((a, b) => a.display_name < b.display_name ? -1 : 1);
}
Palette.prototype._getCount = function (item) { return item.count; };
Palette.prototype._getUri = function (item) { return item.uri; };
Palette.prototype._updateItems = function () {
   const seen = {};
   this._itemArr.forEach(item => {
      if (!this.options.filter(item)) return;
      let parent = this.palette;
      if (!this.options.skipCategories) {
         let cat = this._categoryElements[item.category];
         if (!cat) { cat = new El('cat:' + item.category); this.palette.append(cat); this._categoryElements[item.category] = cat; }
         parent = cat;
      }
      const els = this._itemElements[item.uri] || (this._itemElements[item.uri] = {});
      if (!els[item.item_quality]) { const e = new Wrap(new El(item.uri)); els[item.item_quality] = e; parent.append(e); }
      seen[item.uri] = true;
   });
   Object.keys(this._itemElements).forEach(u => { if (!seen[u]) { Object.values(this._itemElements[u]).forEach(e => e.remove()); delete this._itemElements[u]; } });
};
ctx.countSort.patchPalette(Palette.prototype);

const items = [
   { uri: 'stone', display_name: 'Stone', category: 'resources', count: 400, item_quality: 1 },
   { uri: 'wheat', display_name: 'Wheat', category: 'food', count: 247, item_quality: 1 },
   { uri: 'chair', display_name: 'Chair', category: 'furniture', count: 3, item_quality: 1 },
   { uri: 'log', display_name: 'Log', category: 'resources', count: 172, item_quality: 1 },
];
const p = new Palette(items);
p._updateItems();
const names = el => el.children.map(c => c.name.startsWith('cat:') ? '[' + c.name.slice(4) + ': ' + names(c).join(' ') + ']' : c.name);
const flat = () => names(p.palette).join(' ');

let failed = 0;
function check(cond, msg, got) { console.log((cond ? 'ok:   ' : 'FAIL: ') + msg + (cond ? '' : '  got: ' + got)); if (!cond) failed++; }

const initial = flat();
check(initial === '[furniture: chair] [resources: log stone] [food: wheat]', 'default: categories, by name', initial);
p.setCountSort(true, 0);
check(flat() === 'stone wheat log chair', 'most first: one flat list by count', flat());
p.setCountSort(true, 100);
check(flat() === 'stone wheat log', 'min 100 hides the chair', flat());
check(p.options.filter(items[2]) === true, "the widget's own filter is restored after an update");
items[1].count = 500;   // more wheat comes in
p._updateItems();
check(flat() === 'wheat stone log', 'later updates keep the count order', flat());
p.setCountSort(false, 0);
check(flat() === initial, 'back to A-Z restores the original categories and order', flat());
check(p.options.skipCategories === false, "skipCategories restored to the widget's value");
const cmp = ctx.countSort.byCountDesc(i => i.count);
check([{ count: 1, display_name: 'b' }, { count: 1, display_name: 'a' }].sort(cmp).map(i => i.display_name).join('') === 'ab', 'ties sorted by name');
console.log(failed === 0 ? 'PASS' : 'FAILED ' + failed);
process.exit(failed);

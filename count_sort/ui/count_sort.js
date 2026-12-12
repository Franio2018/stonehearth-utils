// Count Sort: show what you have most of first.
//
// Adds a small "A-Z | Most first | min N" bar to two item lists: the sell list
// in a merchant's shop and the inventory tab of the town window. "Most first"
// shows one flat list (no categories) sorted by how many of each item the town
// has; "min" hides items with fewer than N. The choice is remembered per list
// in the browser storage of the game's UI. Nothing in the game changes; it only
// orders and filters what the lists already show.
//
// It extends the item palette widget (ACE's stonehearth/ui/game/item_palette)
// with a setCountSort(on, minCount) method and attaches the bar when the shop
// dialog or the town view is shown. Scripts of mods load asynchronously, so it
// waits until those classes exist.
(function () {
   var STORE_PREFIX = 'count_sort.';
   var LISTS = [
      { view: 'StonehearthShopBulletinDialog', selector: '#sellList', key: 'shop_sell' },
      { view: 'StonehearthTownView', selector: '#inventoryPalette', key: 'town_inventory' },
   ];

   function load(key) {
      try {
         return JSON.parse(window.localStorage.getItem(STORE_PREFIX + key)) || {};
      } catch (e) {
         return {};
      }
   }

   function store(key, value) {
      try {
         window.localStorage.setItem(STORE_PREFIX + key, JSON.stringify(value));
      } catch (e) {
      }
   }

   // pure helpers (exported for tests)
   function byCountDesc(getCount) {
      return function (a, b) {
         var d = getCount(b) - getCount(a);
         if (d !== 0) {
            return d;
         }
         var an = String(a.display_name || ''), bn = String(b.display_name || '');
         return an < bn ? -1 : (an > bn ? 1 : 0);
      };
   }

   function patchPalette(proto) {
      if (proto._countSortPatched) {
         return;
      }
      proto._countSortPatched = true;
      var originalUpdate = proto._updateItems;

      proto._updateItems = function () {
         var self = this;
         var sorting = !!self._countSortOn;
         var min = self._countSortMin || 0;
         if (sorting && self._itemArr) {
            var getCount = function (item) { return self._getCount(item); };
            self._itemArr = self._itemArr.slice().sort(byCountDesc(getCount));
         }
         var originalFilter = self.options.filter;
         if (min > 0) {
            self.options.filter = function (item) {
               return self._getCount(item) >= min && originalFilter.call(this, item);
            };
         }
         var result;
         try {
            result = originalUpdate.apply(self, arguments);
         } finally {
            self.options.filter = originalFilter;
         }
         if (sorting) {
            // put the elements in the sorted order (the widget only orders them on first add)
            radiant.each(self._itemArr || [], function (i, item) {
               var els = self._itemElements[self._getUri(item)];
               var el = els && els[item.item_quality];
               if (el && el.parent && el.parent().length) {
                  el.parent().append(el);
               }
            });
         }
         return result;
      };

      // on: one flat list by count; off: the widget's own categories and order
      proto.setCountSort = function (on, minCount) {
         var self = this;
         on = !!on;
         minCount = Math.max(0, parseInt(minCount, 10) || 0);
         var layoutChanges = on !== !!self._countSortOn;
         self._countSortOn = on;
         self._countSortMin = minCount;
         if (layoutChanges) {
            if (self._countSortSavedSkip === undefined) {
               self._countSortSavedSkip = !!self.options.skipCategories;
            }
            self.options.skipCategories = on ? true : self._countSortSavedSkip;
            // rebuild: elements sit inside category containers
            radiant.each(self._itemElements || {}, function (uri, qualities) {
               radiant.each(qualities || {}, function (q, el) {
                  if (el) {
                     App.tooltipHelper.removeDynamicTooltip(el);
                     el.remove();
                  }
               });
            });
            self._itemElements = {};
            radiant.each(self._categoryElements || {}, function (c, el) {
               if (el) {
                  el.remove();
               }
            });
            self._categoryElements = {};
            if (self._selectedElement) {
               self._selectedElement = null;
            }
            if (!on && self._itemArr && self.options.sortField) {
               var f = self.options.sortField;
               self._itemArr = self._itemArr.slice().sort(function (a, b) {
                  return a[f] > b[f] ? 1 : (a[f] < b[f] ? -1 : 0);
               });
            }
         }
         if (self._itemArr) {
            self._updateItems();
            if (self._updateAllItemsSearchFilter) {
               self._updateAllItemsSearchFilter();
            }
         }
      };
   }

   function attach(view, list) {
      var $list = view.$ && view.$(list.selector);
      if (!$list || !$list.length || $list.find('.countSortBar').length) {
         return;
      }
      var saved = load(list.key);
      var on = !!saved.on, min = saved.min || 0;
      var bar = $('<div class="countSortBar">').css({ display: 'flex', gap: '6px', 'align-items': 'center', padding: '2px 4px', 'font-size': '12px' });
      var azButton = $('<button type="button">A-Z</button>');
      var countButton = $('<button type="button">Most first</button>');
      var minInput = $('<input type="number" min="0" step="10">').val(min).css({ width: '48px' });
      bar.append(azButton, countButton, $('<span>min</span>'), minInput);

      function apply() {
         azButton.css('font-weight', on ? 'normal' : 'bold');
         countButton.css('font-weight', on ? 'bold' : 'normal');
         store(list.key, { on: on, min: min });
         try {
            $list.stonehearthItemPalette('setCountSort', on, min);
         } catch (e) {
            console.log('count_sort: ' + e);
         }
      }
      azButton.on('click', function () { on = false; apply(); return false; });
      countButton.on('click', function () { on = true; apply(); return false; });
      minInput.on('change', function () { min = Math.max(0, parseInt(minInput.val(), 10) || 0); apply(); });
      // keep typing in the box from reaching the game's hotkeys
      minInput.on('keydown keyup keypress', function (e) { e.stopPropagation(); });

      var search = $list.find('.itemPaletteSearchContainer');
      if (search.length) {
         search.append(bar);
      } else {
         $list.prepend(bar);
      }
      apply();
   }

   function patchView(cls, list) {
      if (cls._countSortPatched) {
         return;
      }
      cls._countSortPatched = true;
      cls.reopen({
         didInsertElement: function () {
            this._super.apply(this, arguments);
            var view = this;
            try {
               attach(view, list);
            } catch (e) {
               console.log('count_sort: ' + e);
            }
         },
      });
   }

   function tryPatch() {
      var widget = window.$ && $.stonehearth && $.stonehearth.stonehearthItemPalette;
      if (!widget || !window.App) {
         return false;
      }
      patchPalette(widget.prototype);
      var done = true;
      LISTS.forEach(function (list) {
         var cls = App[list.view];
         if (cls) {
            patchView(cls, list);
         } else {
            done = false;
         }
      });
      return done;
   }

   window.countSort = { byCountDesc: byCountDesc, patchPalette: patchPalette, tryPatch: tryPatch };

   var tries = 0;
   (function poll() {
      if (tryPatch()) {
         console.log('count_sort: active');
         return;
      }
      if (++tries < 480) {   // up to 2 minutes
         setTimeout(poll, 250);
      } else {
         console.log('count_sort: some views never appeared; patched what was there');
      }
   })();
})();

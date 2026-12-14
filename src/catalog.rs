// Ordering and selection adapted 2026-12-14 from AltTab 11.11.0 (GPL-3.0),
// src/switcher/state/{WindowOrderResolver,SelectionResolver}.swift.
use std::cmp::{Ordering, Reverse};
use std::collections::HashMap;
use std::ffi::{c_char, c_void, CStr, CString};
use std::sync::Arc;

#[derive(Clone, Copy, Debug, Default, Eq, Hash, PartialEq)]
pub struct Key(pub i32, pub u32);

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct Item {
    pub pid: i32,
    pub title: *const c_char,
    pub status: u32,
    pub badge: *const c_char,
    pub number: u32,
    pub space: u32,
    pub app: *const c_char,
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
    pub app_start: u32,
    pub app_length: u32,
    pub title_start: u32,
    pub title_length: u32,
}

#[repr(C)]
pub struct Record {
    item: Item,
    order: u32,
    focused: bool,
    main_window: bool,
    element: *const c_void,
}

#[derive(Default)]
pub struct Window {
    pub key: Key,
    pub focused: bool,
    main_window: bool,
    order: u32,
    attended: u64,
    created: u64,
    anchor: bool,
    element: *const c_void,
    status: u32,
    space: u32,
    bounds: [f64; 4],
    app: CString,
    title: Option<CString>,
    badge: Option<CString>,
}

// One retained native target per row. Only the serial worker messages AX;
// the UI borrows immutable, owned UTF-8 for the lifetime of the frame.
unsafe impl Send for Window {}
unsafe impl Sync for Window {}

impl Drop for Window {
    fn drop(&mut self) {
        if !self.element.is_null() {
            unsafe { CFRelease(self.element) };
        }
    }
}

impl Window {
    pub fn item(&self) -> Item {
        Item {
            pid: self.key.0,
            title: self.title.as_deref().unwrap_or(&self.app).as_ptr(),
            status: self.status,
            badge: self.badge.as_deref().unwrap_or(c"").as_ptr(),
            number: self.key.1,
            space: self.space,
            app: self.app.as_ptr(),
            x: self.bounds[0],
            y: self.bounds[1],
            width: self.bounds[2],
            height: self.bounds[3],
            ..Item::default()
        }
    }

    pub fn perform(&self, action: crate::input::Action) {
        unsafe { rt_perform(self.key.0, self.element, action as u8) };
    }

    pub fn recency(&self) -> impl Ord {
        (!self.focused, Reverse(self.attended), self.order)
    }

    fn representative(&self) -> impl Ord + Copy {
        // An attended window wins even if the app nominated another main
        // window in the meantime. Fall back to main, z-order, then creation.
        (
            !self.focused,
            Reverse(self.attended),
            !self.main_window,
            self.order,
            Reverse(self.created),
        )
    }
}

extern "C" {
    fn CFRetain(object: *const c_void) -> *const c_void;
    fn CFRelease(object: *const c_void);
    fn rt_scan(context: *mut c_void, profile: u8, front: i32);
    fn rt_compare_names(left: *const c_void, right: *const c_void) -> isize;
    fn rt_perform(pid: i32, element: *const c_void, action: u8);
}

#[derive(Default)]
struct Catalog {
    windows: Vec<Window>,
    sort: u8,
    at_end: u8,
    one_per_app: bool,
}

#[no_mangle]
unsafe extern "C" fn rt_order(context: *mut Catalog, sort: u8, at_end: u8, one_per_app: bool) {
    let list = &mut *context;
    list.sort = sort;
    list.at_end = at_end;
    list.one_per_app = one_per_app;
}

#[no_mangle]
unsafe extern "C" fn rt_window(context: *mut Catalog, record: *const Record) {
    let w = &*record;
    let i = &w.item;
    let app = CStr::from_ptr(i.app);
    let title = CStr::from_ptr(i.title);
    let badge = CStr::from_ptr(i.badge);
    (*context).windows.push(Window {
        key: Key(i.pid, i.number),
        focused: w.focused,
        main_window: w.main_window,
        order: w.order,
        element: CFRetain(w.element),
        status: i.status,
        space: i.space,
        bounds: [i.x, i.y, i.width, i.height],
        app: app.to_owned(),
        title: (title != app).then(|| title.to_owned()),
        badge: (!badge.is_empty()).then(|| badge.to_owned()),
        ..Window::default()
    });
}

#[derive(Default)]
struct Stamp {
    attended: u64,
    created: u64,
}

#[derive(Default)]
pub struct Recent {
    // Identities only. A profile can omit a live window, so keep history
    // across filtered scans, without retaining titles or native objects.
    history: HashMap<Key, Stamp>,
    clock: u64,
}

impl Recent {
    pub fn record(&mut self, key: Key) {
        self.clock += 1;
        self.history.entry(key).or_default().attended = self.clock;
        self.prune();
    }

    fn prune(&mut self) {
        if self.history.len() > 2048 {
            let cutoff = self.clock.saturating_sub(1024);
            self.history
                .retain(|_, s| s.attended.max(s.created) >= cutoff);
        }
    }

    pub fn scan(&mut self, profile: u8, front: i32) -> Arc<Vec<Window>> {
        let mut list = Catalog::default();
        unsafe { rt_scan(std::ptr::from_mut(&mut list).cast(), profile, front) };
        self.order(&mut list, front, |a, b| unsafe {
            rt_compare_names(a.element, b.element).cmp(&0)
        });
        Arc::new(list.windows)
    }

    fn order(
        &mut self,
        list: &mut Catalog,
        front: i32,
        names: impl Fn(&Window, &Window) -> Ordering,
    ) {
        let windows = &mut list.windows;
        let mut representatives = HashMap::new();
        // New windows in a single snapshot share a discovery generation;
        // WindowServer numbers break ties independent of app enumeration.
        self.clock += 1;
        for (index, w) in windows.iter_mut().enumerate() {
            let stamp = self.history.entry(w.key).or_default();
            if stamp.created == 0 {
                stamp.created = self.clock;
            }
            w.created = stamp.created;
            w.attended = stamp.attended;
            if list.one_per_app {
                let candidate = (w.representative(), index);
                let best = representatives.entry(w.key.0).or_insert(candidate);
                if candidate < *best {
                    *best = candidate;
                }
            }
        }
        self.prune();
        if list.one_per_app {
            let mut index = 0;
            windows.retain(|w| {
                let keep = representatives[&w.key.0].1 == index;
                index += 1;
                keep
            });
        }
        // The status bit values encode bucket precedence: windowless,
        // hidden, minimized. Fullscreen only supports Show and Hide.
        let space = |n| match n {
            u32::MAX => 0, // sticky windows precede numbered Spaces
            0 => u32::MAX,
            n => n,
        };
        windows.sort_by(|a, b| {
            let bucket = |w: &Window| w.status as u8 & list.at_end;
            bucket(a)
                .cmp(&bucket(b))
                .then_with(|| match list.sort {
                    1 => (b.created, b.key.1).cmp(&(a.created, a.key.1)),
                    2 => names(a, b),
                    3 => space(a.space)
                        .cmp(&space(b.space))
                        .then_with(|| names(a, b)),
                    _ => Ordering::Equal,
                })
                .then_with(|| a.recency().cmp(&b.recency()))
        });
        if list.sort != 0 && front > 0 {
            if let Some(w) = windows
                .iter_mut()
                .filter(|w| w.key.1 != 0)
                .min_by_key(|w| w.recency())
            {
                w.anchor = true;
            }
        }
    }
}

pub fn initial(list: &[Window], reverse: bool) -> usize {
    if let Some(index) = list.iter().position(|w| w.anchor) {
        return if reverse {
            (index + list.len() - 1) % list.len()
        } else {
            index
        };
    }
    if reverse {
        list.len().saturating_sub(1)
    } else {
        usize::from(list.len() > 1 && list[0].focused && list[0].status & list[1].status & 1 == 0)
    }
}

pub fn row(index: usize, len: usize, columns: usize, direction: isize) -> usize {
    let rows = len.div_ceil(columns);
    let next = (index / columns)
        .checked_add_signed(direction)
        .unwrap_or(rows - 1)
        % rows;
    (next * columns + index % columns).min(len - 1)
}

#[cfg(test)]
mod tests {
    use super::*;
    fn window(pid: i32, n: u32, status: u32) -> Window {
        let mut w = Window::default();
        w.key = Key(pid, n);
        w.order = n;
        w.status = status;
        w
    }

    fn ids(list: &Catalog) -> Vec<u32> {
        list.windows.iter().map(|w| w.key.1).collect()
    }

    #[test]
    fn same_app_recent_windows_then_windowless() {
        let mut history = Recent::default();
        for id in [4, 3, 4, 0] {
            history.record(Key(1, id));
        }
        let mut list = Catalog {
            windows: vec![
                window(1, 0, 8),
                window(1, 3, 0),
                window(1, 2, 0),
                window(1, 4, 0),
            ],
            at_end: 8,
            ..Catalog::default()
        };
        list.windows[2].focused = true;
        history.order(&mut list, 1, |_, _| unreachable!());
        assert_eq!(ids(&list), [2, 4, 3, 0]);
        let windows = &list.windows;
        assert_eq!(initial(windows, false), 1);
        assert_eq!(initial(windows, true), 3);
        assert_eq!(initial(&windows[1..], false), 0);
        assert_eq!(initial(&windows[..1], false), 0);
        assert_eq!(initial(&[], true), 0);
    }

    #[test]
    fn space_order_buckets_and_focus_ties() {
        let mut history = Recent::default();
        history.record(Key(1, 4));
        let mut list = Catalog {
            sort: 3,
            at_end: 11,
            ..Catalog::default()
        };
        for (id, status, space) in [
            (0, 8, 0),
            (1, 2, 1),
            (2, 1, 1),
            (3, 0, 2),
            (4, 0, 2),
            (5, 0, 0),
            (6, 0, u32::MAX),
            (7, 0, 1),
            (8, 3, 1),
        ] {
            let mut w = window(1, id, status);
            w.space = space;
            list.windows.push(w);
        }
        history.order(&mut list, 1, |_, _| Ordering::Equal);
        assert_eq!(ids(&list), [6, 7, 4, 3, 5, 2, 1, 8, 0]);
        assert_eq!(initial(&list.windows, false), 2);
        assert_eq!(initial(&list.windows, true), 1);
    }

    #[test]
    fn representative_is_chosen_before_display_order() {
        let mut history = Recent::default();
        history.record(Key(1, 1));
        history.record(Key(2, 3));
        let mut list = Catalog {
            sort: 1,
            one_per_app: true,
            ..Catalog::default()
        };
        for id in 1u32..=6 {
            let mut w = window(id.div_ceil(2) as i32, id, 0);
            w.main_window = id % 2 == 0;
            w.focused = id == 4;
            list.windows.push(w);
        }
        history.order(&mut list, 2, |_, _| unreachable!());
        assert_eq!(ids(&list), [6, 4, 1]);
        assert_eq!(initial(&list.windows, false), 1);
    }

    #[test]
    fn vertical_navigation_wraps_short_last_row() {
        assert_eq!(row(5, 9, 7, 1), 8);
        assert_eq!(row(0, 9, 7, -1), 7);
        assert_eq!(row(8, 9, 7, 1), 1);
        assert_eq!(row(2, 4, 7, -1), 2);
    }
}

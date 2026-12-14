mod catalog;
mod input;
mod search;

use catalog::{Item, Key, Recent, Window};
use input::{Action, Command, Keys, ACTIONS, GESTURE};
use search::ResultRow;
use std::cell::RefCell;
use std::ffi::{c_char, c_void, CStr, CString};
use std::sync::{mpsc, Arc, LazyLock};
use std::time::{Duration, Instant};

extern "C" {
    fn rt_run();
    fn rt_front() -> i32;
    fn rt_columns() -> usize;
    fn rt_show(items: *const Item, count: usize, selected: usize, profile: u8, searching: bool);
    fn rt_hide();
    fn rt_dispatch_frame(frame: *mut c_void);
    fn rt_passthrough() -> bool;
    fn rt_session_start();
    fn rt_flush_text();
}

// AX messages and search never block the event tap or AppKit. A session keeps
// one inventory; typing and moving the selection do not rescan any apps.
static WORKER: LazyLock<mpsc::Sender<Message>> = LazyLock::new(|| {
    let (tx, rx) = mpsc::channel();
    std::thread::Builder::new()
        .name("window-list".into())
        .spawn(move || run(rx))
        .unwrap();
    tx
});

enum Message {
    Recent(Key),
    Start {
        generation: u64,
        profile: u8,
        front: i32,
        reverse: bool,
        searching: bool,
        deadline: Instant,
    },
    Control(Command, usize, Option<Key>),
    Query(CString),
    Refresh,
}

fn send(message: Message) {
    WORKER.send(message).unwrap();
}

#[derive(Default)]
struct Input {
    keys: Keys,
    generation: u64,
    delay: u32,
    items: Vec<Item>,
    presented: Option<Box<Frame>>,
}
thread_local! { static INPUT: RefCell<Input> = RefCell::new(Input::default()); }

#[no_mangle]
extern "C" fn rt_options(count: u8, arrows: bool, vim: bool, delay: u32) {
    INPUT.with_borrow_mut(|state| {
        state.keys.settings(count, arrows, vim);
        state.delay = delay;
    });
}

#[no_mangle]
extern "C" fn rt_bind(slot: u8, key: u16, flags: u64, hold: u64, release: u8) {
    INPUT.with_borrow_mut(|s| s.keys.bind(slot, key, flags, hold, release));
}

fn control(command: Command, target: Option<Key>) {
    match command {
        Command::Start { profile, reverse } => {
            let (generation, delay, searching) = INPUT.with_borrow_mut(|s| {
                s.generation += 1;
                s.presented = None;
                (s.generation, s.delay, s.keys.searching)
            });
            let deadline = Instant::now() + Duration::from_millis(delay.into());
            unsafe { rt_session_start() };
            send(Message::Start {
                generation,
                profile,
                front: unsafe { rt_front() },
                reverse,
                searching,
                deadline,
            });
        }
        _ => {
            if matches!(command, Command::Cancel | Command::Act(Action::Focus)) {
                INPUT.with_borrow_mut(|s| {
                    s.keys.end();
                    s.presented = None;
                    s.items.clear();
                });
                unsafe { rt_hide() };
            }
            let columns = if matches!(command, Command::Row(_)) {
                unsafe { rt_columns() }.max(1)
            } else {
                1
            };
            send(Message::Control(command, columns, target));
        }
    }
}

#[no_mangle]
extern "C" fn rt_input(ty: u32, key: u16, flags: u64, repeat: bool) -> bool {
    let (consume, command) = INPUT.with_borrow_mut(|s| {
        s.keys
            .input(ty, key, flags, repeat, || unsafe { !rt_passthrough() })
    });
    if let Some(command) = command {
        control(command, None);
    }
    consume
}

#[no_mangle]
extern "C" fn rt_open() -> bool {
    let command = INPUT.with_borrow_mut(|s| s.keys.begin(0, false, false));
    control(command, None);
    true
}

#[no_mangle]
extern "C" fn rt_active() -> bool {
    INPUT.with_borrow(|s| s.keys.active())
}
#[no_mangle]
extern "C" fn rt_searching() -> bool {
    INPUT.with_borrow(|s| s.keys.searching)
}

#[no_mangle]
extern "C" fn rt_search_toggle() {
    if rt_active() {
        control(INPUT.with_borrow_mut(|s| s.keys.toggle()), None);
    }
}

#[no_mangle]
unsafe extern "C" fn rt_search(query: *const c_char) {
    if rt_searching() {
        send(Message::Query(CStr::from_ptr(query).to_owned()));
    }
}

#[no_mangle]
extern "C" fn rt_gesture_begin(reverse: bool) -> bool {
    if rt_active() || unsafe { rt_passthrough() } {
        return false;
    }
    control(
        INPUT.with_borrow_mut(|s| s.keys.begin(GESTURE, reverse, false)),
        None,
    );
    true
}
#[no_mangle]
extern "C" fn rt_gesture_move(x: i32, y: i32) {
    rt_navigate(x, y);
}
#[no_mangle]
extern "C" fn rt_gesture_end(cancel: bool) {
    if !INPUT.with_borrow(|s| s.keys.gesture()) {
        return;
    }
    if cancel {
        rt_cancel()
    } else if let Some(command) = INPUT.with_borrow_mut(|s| s.keys.release()) {
        control(command, None);
    }
}

#[no_mangle]
extern "C" fn rt_navigate(x: i32, y: i32) {
    if !rt_active() {
        return;
    }
    if y != 0 {
        control(Command::Row(y as isize), None);
    } else if x != 0 {
        control(Command::Step(x as isize), None);
    }
}

// Mouse actions address the identity under the pointer, not a stale index
// after a search, a window close, or a delayed refresh.
fn tile(index: usize, command: Command) {
    let key = INPUT.with_borrow(|s| s.presented.as_ref()?.window(index).map(|w| w.key));
    if key.is_some() {
        control(command, key);
    }
}
#[no_mangle]
extern "C" fn rt_choose(index: usize) {
    tile(index, Command::Act(Action::Focus));
}
#[no_mangle]
extern "C" fn rt_select(index: usize) {
    tile(index, Command::Select);
}
#[no_mangle]
extern "C" fn rt_tile_action(index: usize, action: u8) {
    if let Some(&a) = ACTIONS.get(action as usize) {
        tile(index, Command::Act(a));
    }
}
#[no_mangle]
extern "C" fn rt_cancel() {
    if rt_active() {
        control(Command::Cancel, None);
    }
}
#[no_mangle]
extern "C" fn rt_record(pid: i32, number: u32) {
    send(Message::Recent(Key(pid, number)));
}
#[no_mangle]
extern "C" fn rt_refresh() {
    if rt_active() {
        send(Message::Refresh);
    }
}

#[derive(Clone)]
struct Frame {
    generation: u64,
    profile: u8,
    searching: bool,
    windows: Arc<Vec<Window>>,
    results: Option<Arc<Vec<ResultRow>>>,
    selected: usize,
}
impl Frame {
    fn len(&self) -> usize {
        self.results
            .as_ref()
            .map_or(self.windows.len(), |r| r.len())
    }
    fn window(&self, index: usize) -> Option<&Window> {
        let i = if let Some(r) = &self.results {
            r.get(index)?.index
        } else {
            index
        };
        self.windows.get(i)
    }
    fn index(&self, key: Key) -> Option<usize> {
        (0..self.len()).find(|&i| self.window(i).is_some_and(|w| w.key == key))
    }
    fn display(&self) {
        unsafe { rt_dispatch_frame(Box::into_raw(Box::new(self.clone())).cast()) };
    }
    fn same_inventory(&self, other: &Self) -> bool {
        Arc::ptr_eq(&self.windows, &other.windows)
            && match (&self.results, &other.results) {
                (None, None) => true,
                (Some(a), Some(b)) => Arc::ptr_eq(a, b),
                _ => false,
            }
    }
}

#[no_mangle]
unsafe extern "C" fn rt_present(pointer: *mut c_void) {
    // Exactly one main-queue invocation per Box transferred by display().
    let frame = Box::from_raw(pointer.cast::<Frame>());
    let (len, selected, profile, searching) =
        (frame.len(), frame.selected, frame.profile, frame.searching);
    let items = INPUT.with_borrow_mut(|s| {
        if !s.keys.active() || s.generation != frame.generation || s.keys.searching != searching {
            return None;
        }
        if !s
            .presented
            .as_ref()
            .is_some_and(|p| p.same_inventory(&frame))
        {
            s.items.clear();
            if let Some(results) = &frame.results {
                s.items
                    .extend(results.iter().map(|r| r.item(&frame.windows[r.index])));
            } else {
                s.items.extend(frame.windows.iter().map(Window::item));
            }
        }
        s.presented = Some(frame);
        Some(s.items.as_ptr())
    });
    if let Some(items) = items {
        if len == 0 && !searching {
            rt_cancel();
        } else {
            rt_show(items, len, selected, profile, searching);
            if searching {
                rt_flush_text();
            }
        }
    }
}

struct Session {
    frame: Frame,
    front: i32,
    query: CString,
    show_at: Option<Instant>,
    refresh_at: Option<Instant>,
}
impl Session {
    fn deadline(&self) -> Option<Instant> {
        self.show_at.into_iter().chain(self.refresh_at).min()
    }
    fn refresh(&mut self) {
        self.refresh_at
            .get_or_insert_with(|| Instant::now() + Duration::from_millis(160));
    }
    fn tick(&mut self, history: &mut Recent) {
        let now = Instant::now();
        let frame = &mut self.frame;
        if self.refresh_at.is_some_and(|t| t <= now) {
            self.refresh_at = None;
            let selected = frame.window(frame.selected).map(|w| w.key);
            frame.windows = history.scan(frame.profile, self.front);
            frame.results = search::rank(&frame.windows, &self.query);
            frame.selected = selected
                .and_then(|key| frame.index(key))
                .unwrap_or_else(|| frame.selected.min(frame.len().saturating_sub(1)));
        }
        if self.show_at.is_some_and(|t| t <= now) {
            self.show_at = None;
        }
        if self.show_at.is_none() {
            frame.display();
        }
    }
    fn query(&mut self, query: CString) {
        if !self.frame.searching || self.query == query {
            return;
        }
        self.query = query;
        self.frame.results = search::rank(&self.frame.windows, &self.query);
        self.frame.selected = 0;
        if self.show_at.is_none() {
            self.frame.display();
        }
    }
    fn update(&mut self, command: Command, columns: usize, target: Option<Key>) -> bool {
        let frame = &mut self.frame;
        let len = frame.len();
        if let Some(key) = target {
            let Some(i) = frame.index(key) else {
                return command != Command::Act(Action::Focus);
            };
            if command == Command::Select && frame.selected == i {
                return true;
            }
            frame.selected = i;
        }
        match command {
            Command::Cancel => return false,
            Command::Search(editing) => {
                frame.searching = editing;
                if !editing {
                    let selected = frame.window(frame.selected).map(|w| w.key);
                    self.query = CString::default();
                    frame.results = None;
                    frame.selected = selected.and_then(|k| frame.index(k)).unwrap_or(0);
                }
            }
            Command::Act(action) => {
                if let Some(w) = frame.window(frame.selected) {
                    w.perform(action);
                } else {
                    return action != Action::Focus;
                }
                if action == Action::Focus {
                    return false;
                }
                // While the Dock animates or a window changes Spaces, AX can
                // temporarily return no windows for the entire application.
                // Keep the selected identity until the transition finishes.
                let settle_ms = match action {
                    Action::Fullscreen => 1200,
                    Action::Minimize | Action::Hide => 650,
                    _ => 160,
                };
                self.refresh_at = Some(Instant::now() + Duration::from_millis(settle_ms));
                return true;
            }
            _ if len == 0 => return true,
            Command::Step(delta) => {
                frame.selected = (frame.selected as isize + delta).rem_euclid(len as isize) as usize
            }
            Command::Row(delta) => {
                frame.selected = catalog::row(frame.selected, len, columns, delta)
            }
            Command::Select => {}
            Command::Start { .. } => unreachable!(),
        }
        if self.show_at.is_none() {
            frame.display();
        }
        true
    }
}

fn run(rx: mpsc::Receiver<Message>) {
    let mut history = Recent::default();
    let mut session: Option<Session> = None;
    loop {
        let message = if let Some(deadline) = session.as_ref().and_then(Session::deadline) {
            match rx.recv_timeout(deadline.saturating_duration_since(Instant::now())) {
                Ok(m) => m,
                Err(mpsc::RecvTimeoutError::Timeout) => {
                    session.as_mut().unwrap().tick(&mut history);
                    continue;
                }
                Err(_) => return,
            }
        } else if let Ok(m) = rx.recv() {
            m
        } else {
            return;
        };
        match message {
            Message::Recent(key) => history.record(key),
            Message::Start {
                generation,
                profile,
                front,
                reverse,
                searching,
                deadline,
            } => {
                let windows = history.scan(profile, front);
                let selected = catalog::initial(&windows, reverse);
                session = Some(Session {
                    frame: Frame {
                        generation,
                        profile,
                        searching,
                        windows,
                        results: None,
                        selected,
                    },
                    front,
                    query: CString::default(),
                    show_at: Some(deadline),
                    refresh_at: None,
                });
            }
            Message::Control(command, columns, key) => {
                if let Some(active) = &mut session {
                    if !active.update(command, columns, key) {
                        session = None;
                    }
                }
            }
            Message::Query(query) => {
                if let Some(active) = &mut session {
                    active.query(query);
                }
            }
            Message::Refresh => {
                if let Some(active) = &mut session {
                    active.refresh();
                }
            }
        }
    }
}
fn main() {
    unsafe { rt_run() };
}

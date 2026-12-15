//! Where one phone has placed controls: pages of a snap grid, like widgets on
//! an Android home screen, and folders that open pages of their own. Each
//! paired phone has its own arrangement, stored on the PC and edited on the
//! phone.

use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use uuid::Uuid;

use crate::library::{is_hex_color, MAX_LABEL_CHARS};
use crate::Library;

pub const MIN_COLS: u8 = 2;
pub const MAX_COLS: u8 = 8;
pub const MIN_ROWS: u8 = 2;
pub const MAX_ROWS: u8 = 12;
pub const MAX_PAGES: usize = 10;
pub const DEFAULT_COLS: u8 = 4;
pub const DEFAULT_ROWS: u8 = 6;
pub const MAX_FOLDERS: usize = 50;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Arrangement {
    /// Bumped by the core on every save; phones compare it to their cache.
    pub version: u64,
    pub cols: u8,
    pub rows: u8,
    pub pages: Vec<Page>,
    /// Folders, each placed by exactly one widget, on the pages above or in
    /// another folder. Their pages share the grid.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub folders: Vec<Folder>,
}

/// A widget that opens pages of its own, like a folder on a home screen.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Folder {
    pub id: Uuid,
    pub name: String,
    /// `#RRGGBB`.
    pub color: String,
    pub pages: Vec<Page>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Page {
    pub widgets: Vec<Widget>,
}

/// A control or a folder placed on a page: exactly one of `control_id` and
/// `folder_id` is set. The same control may be placed more than once.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Widget {
    pub id: Uuid,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub control_id: Option<Uuid>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub folder_id: Option<Uuid>,
    pub col: u8,
    pub row: u8,
    pub width: u8,
    pub height: u8,
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum ArrangementError {
    #[error("the grid must be between {MIN_COLS}x{MIN_ROWS} and {MAX_COLS}x{MAX_ROWS}")]
    GridSize,
    #[error("there must be 1 to {MAX_PAGES} pages")]
    PageCount,
    #[error("a widget on page {0} is outside the grid")]
    OutOfBounds(usize),
    #[error("two widgets overlap on page {0}")]
    Overlap(usize),
    #[error("two widgets share the id {0}")]
    DuplicateId(Uuid),
    #[error("widget {0} must show either a control or a folder")]
    BadWidget(Uuid),
    #[error("there can be at most {MAX_FOLDERS} folders")]
    TooManyFolders,
    #[error("folder {0} needs a name of at most {MAX_LABEL_CHARS} characters, a #RRGGBB color and 1 to {MAX_PAGES} pages")]
    BadFolder(Uuid),
    #[error("folder {0} must be placed exactly once, on the deck or in another folder")]
    FolderPlacement(Uuid),
}

impl Widget {
    /// A new widget showing a control.
    pub fn control(control_id: Uuid, col: u8, row: u8, width: u8, height: u8) -> Self {
        Widget { id: Uuid::new_v4(), control_id: Some(control_id), folder_id: None, col, row, width, height }
    }

    /// A new widget opening a folder.
    pub fn folder(folder_id: Uuid, col: u8, row: u8, width: u8, height: u8) -> Self {
        Widget { id: Uuid::new_v4(), control_id: None, folder_id: Some(folder_id), col, row, width, height }
    }

    fn cells(&self) -> impl Iterator<Item = (u8, u8)> + '_ {
        (self.row..self.row + self.height).flat_map(move |r| (self.col..self.col + self.width).map(move |c| (r, c)))
    }
}

impl Arrangement {
    pub fn empty(cols: u8, rows: u8) -> Self {
        Arrangement { version: 1, cols, rows, pages: vec![Page::default()], folders: vec![] }
    }

    /// Places every control of `library` in order, each at its default size,
    /// filling pages one after another.
    pub fn auto(library: &Library, cols: u8, rows: u8) -> Self {
        let mut a = Self::empty(cols, rows);
        for c in &library.controls {
            let (w, h) = c.kind.default_size();
            if !a.place_anywhere(c.id, w, h) {
                break;
            }
        }
        a
    }

    /// Adds a widget at the first free spot, starting a new page if needed.
    /// Returns false when every page is full and no page can be added.
    pub fn place_anywhere(&mut self, control_id: Uuid, width: u8, height: u8) -> bool {
        let (w, h) = (width.clamp(1, self.cols), height.clamp(1, self.rows));
        for page in 0..self.pages.len() {
            if let Some((col, row)) = self.first_free(page, w, h) {
                self.pages[page].widgets.push(Widget::control(control_id, col, row, w, h));
                return true;
            }
        }
        if self.pages.len() >= MAX_PAGES {
            return false;
        }
        self.pages.push(Page::default());
        self.pages.last_mut().unwrap().widgets.push(Widget::control(control_id, 0, 0, w, h));
        true
    }

    /// The top-left cell (col, row) of the first free `width` x `height` area on `page`, row by row.
    pub fn first_free(&self, page: usize, width: u8, height: u8) -> Option<(u8, u8)> {
        let used: HashSet<(u8, u8)> = self.pages[page].widgets.iter().flat_map(|w| w.cells()).collect();
        for row in 0..=self.rows.checked_sub(height)? {
            for col in 0..=self.cols.checked_sub(width)? {
                let free = (row..row + height).all(|r| (col..col + width).all(|c| !used.contains(&(r, c))));
                if free {
                    return Some((col, row));
                }
            }
        }
        None
    }

    /// Every page: the deck's, then each folder's.
    fn all_pages(&self) -> impl Iterator<Item = &Page> {
        self.pages.iter().chain(self.folders.iter().flat_map(|f| &f.pages))
    }

    /// Removes widgets whose control is not in `ids`; folders stay. Returns
    /// whether any were removed.
    pub fn retain_controls(&mut self, ids: &HashSet<Uuid>) -> bool {
        let mut removed = false;
        let pages = self.pages.iter_mut().chain(self.folders.iter_mut().flat_map(|f| &mut f.pages));
        for page in pages {
            let before = page.widgets.len();
            page.widgets.retain(|w| w.control_id.is_none_or(|id| ids.contains(&id)));
            removed |= page.widgets.len() != before;
        }
        removed
    }

    pub fn validate(&self) -> Result<(), ArrangementError> {
        if !(MIN_COLS..=MAX_COLS).contains(&self.cols) || !(MIN_ROWS..=MAX_ROWS).contains(&self.rows) {
            return Err(ArrangementError::GridSize);
        }
        if self.pages.is_empty() || self.pages.len() > MAX_PAGES {
            return Err(ArrangementError::PageCount);
        }
        if self.folders.len() > MAX_FOLDERS {
            return Err(ArrangementError::TooManyFolders);
        }
        let mut folders = HashMap::new();
        for f in &self.folders {
            let ok = f.name.chars().count() <= MAX_LABEL_CHARS
                && is_hex_color(&f.color)
                && (1..=MAX_PAGES).contains(&f.pages.len());
            if !ok || folders.insert(f.id, f).is_some() {
                return Err(ArrangementError::BadFolder(f.id));
            }
        }
        // Each folder is placed once, and only by a page reachable from the
        // deck's, so folders form a tree hanging from the deck.
        let mut placed = HashSet::new();
        let mut reach: Vec<&[Page]> = vec![&self.pages];
        while let Some(pages) = reach.pop() {
            for folder_id in pages.iter().flat_map(|p| &p.widgets).filter_map(|w| w.folder_id) {
                let folder = folders.get(&folder_id).ok_or(ArrangementError::FolderPlacement(folder_id))?;
                if !placed.insert(folder_id) {
                    return Err(ArrangementError::FolderPlacement(folder_id));
                }
                reach.push(&folder.pages);
            }
        }
        if let Some(f) = self.folders.iter().find(|f| !placed.contains(&f.id)) {
            return Err(ArrangementError::FolderPlacement(f.id));
        }
        let mut ids = HashSet::new();
        for (p, page) in self.all_pages().enumerate() {
            let mut cells = HashSet::new();
            for w in &page.widgets {
                if !ids.insert(w.id) {
                    return Err(ArrangementError::DuplicateId(w.id));
                }
                if w.control_id.is_some() == w.folder_id.is_some() {
                    return Err(ArrangementError::BadWidget(w.id));
                }
                let fits = w.width >= 1
                    && w.height >= 1
                    && u16::from(w.col) + u16::from(w.width) <= u16::from(self.cols)
                    && u16::from(w.row) + u16::from(w.height) <= u16::from(self.rows);
                if !fits {
                    return Err(ArrangementError::OutOfBounds(p));
                }
                if !w.cells().all(|cell| cells.insert(cell)) {
                    return Err(ArrangementError::Overlap(p));
                }
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Control, ControlKind, VmTarget};

    fn widget(col: u8, row: u8, width: u8, height: u8) -> Widget {
        Widget::control(Uuid::new_v4(), col, row, width, height)
    }

    fn folder(name: &str, pages: Vec<Page>) -> Folder {
        Folder { id: Uuid::new_v4(), name: name.into(), color: "#F59E0B".into(), pages }
    }

    #[test]
    fn auto_places_controls_in_order_and_overflows_to_new_pages() {
        let mut lib = Library::starter();
        lib.controls.push(Control {
            id: Uuid::new_v4(),
            label: "Mic".into(),
            color: "#000000".into(),
            kind: ControlKind::VmGain { target: VmTarget::strip(0), meter: true },
        });
        let a = Arrangement::auto(&lib, 2, 3);
        a.validate().unwrap();
        // Four 1x1 buttons fill page 1's top two rows; the 2x4 fader, clamped
        // to the 2x3 grid, cannot fit there.
        assert_eq!(a.pages.len(), 2);
        assert_eq!(a.pages[0].widgets.len(), 4);
        let fader = &a.pages[1].widgets[0];
        assert_eq!((fader.col, fader.row, fader.width, fader.height), (0, 0, 2, 3));
    }

    #[test]
    fn first_free_skips_occupied_cells() {
        let mut a = Arrangement::empty(3, 3);
        a.pages[0].widgets.push(widget(0, 0, 2, 2));
        assert_eq!(a.first_free(0, 1, 1), Some((2, 0)));
        assert_eq!(a.first_free(0, 2, 1), Some((0, 2)));
        assert_eq!(a.first_free(0, 3, 3), None);
        assert_eq!(a.first_free(0, 4, 1), None);
    }

    #[test]
    fn retain_controls_drops_dangling_widgets() {
        let mut a = Arrangement::empty(4, 4);
        let keep = widget(0, 0, 1, 1);
        a.pages[0].widgets = vec![keep.clone(), widget(1, 0, 1, 1)];
        assert!(a.retain_controls(&HashSet::from([keep.control_id.unwrap()])));
        assert_eq!(a.pages[0].widgets, vec![keep.clone()]);

        // Inside folders too; folder widgets stay.
        let f = folder("F", vec![Page { widgets: vec![keep.clone(), widget(1, 0, 1, 1)] }]);
        let opener = Widget::folder(f.id, 1, 0, 1, 1);
        a.pages[0].widgets.push(opener.clone());
        a.folders.push(f);
        assert!(a.retain_controls(&HashSet::from([keep.control_id.unwrap()])));
        assert_eq!(a.pages[0].widgets, vec![keep.clone(), opener]);
        assert_eq!(a.folders[0].pages[0].widgets, vec![keep]);
    }

    #[test]
    fn folders_form_a_tree_from_the_deck() {
        let inner = folder("Inner", vec![Page::default()]);
        let outer = folder("Outer", vec![Page { widgets: vec![Widget::folder(inner.id, 0, 0, 1, 1), widget(1, 0, 1, 1)] }]);
        let mut a = Arrangement::empty(4, 4);
        a.pages[0].widgets.push(Widget::folder(outer.id, 0, 0, 1, 1));
        a.folders = vec![outer.clone(), inner.clone()];
        a.validate().unwrap();

        // Folder pages are checked like the deck's.
        let mut b = a.clone();
        b.folders[0].pages[0].widgets.push(widget(1, 0, 1, 1));
        assert_eq!(b.validate(), Err(ArrangementError::Overlap(1)));

        // Placed twice, or not at all.
        let mut b = a.clone();
        b.pages[0].widgets.push(Widget::folder(inner.id, 1, 0, 1, 1));
        assert_eq!(b.validate(), Err(ArrangementError::FolderPlacement(inner.id)));
        let mut b = a.clone();
        b.folders[0].pages[0].widgets.remove(0);
        assert_eq!(b.validate(), Err(ArrangementError::FolderPlacement(inner.id)));

        // A folder that only places itself is not reachable from the deck.
        let mut b = a.clone();
        b.folders[1].pages[0].widgets.push(Widget::folder(inner.id, 0, 0, 1, 1));
        b.folders[0].pages[0].widgets.remove(0);
        assert_eq!(b.validate(), Err(ArrangementError::FolderPlacement(inner.id)));

        let mut b = a.clone();
        b.pages[0].widgets.push(Widget::folder(Uuid::new_v4(), 1, 0, 1, 1));
        assert!(matches!(b.validate(), Err(ArrangementError::FolderPlacement(_))));

        let mut b = a.clone();
        b.folders[1].pages.clear();
        assert_eq!(b.validate(), Err(ArrangementError::BadFolder(inner.id)));
        let mut b = a.clone();
        b.folders[1].color = "orange".into();
        assert_eq!(b.validate(), Err(ArrangementError::BadFolder(inner.id)));

        let mut b = a;
        b.pages[0].widgets[0].control_id = Some(Uuid::new_v4());
        assert!(matches!(b.validate(), Err(ArrangementError::BadWidget(_))));
    }

    #[test]
    fn rejects_bad_arrangements() {
        let base = Arrangement::empty(4, 4);

        let mut a = base.clone();
        a.cols = 1;
        assert_eq!(a.validate(), Err(ArrangementError::GridSize));

        let mut a = base.clone();
        a.pages.clear();
        assert_eq!(a.validate(), Err(ArrangementError::PageCount));

        let mut a = base.clone();
        a.pages[0].widgets = vec![widget(3, 0, 2, 1)];
        assert_eq!(a.validate(), Err(ArrangementError::OutOfBounds(0)));

        let mut a = base.clone();
        a.pages[0].widgets = vec![widget(0, 0, 0, 1)];
        assert_eq!(a.validate(), Err(ArrangementError::OutOfBounds(0)));

        let mut a = base.clone();
        a.pages[0].widgets = vec![widget(0, 0, 2, 2), widget(1, 1, 1, 1)];
        assert_eq!(a.validate(), Err(ArrangementError::Overlap(0)));

        // The same cells on different pages are fine; the same widget id is not.
        let mut a = base;
        let w = widget(0, 0, 1, 1);
        a.pages = vec![Page { widgets: vec![w.clone()] }, Page { widgets: vec![widget(0, 0, 1, 1)] }];
        a.validate().unwrap();
        a.pages[1].widgets.push(Widget { col: 1, ..w.clone() });
        assert_eq!(a.validate(), Err(ArrangementError::DuplicateId(w.id)));
    }
}

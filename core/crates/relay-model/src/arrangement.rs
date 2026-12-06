//! Where one phone has placed controls: pages of a snap grid, like widgets on
//! an Android home screen. Each paired phone has its own arrangement, stored
//! on the PC and edited on the phone.

use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use uuid::Uuid;

use crate::Library;

pub const MIN_COLS: u8 = 2;
pub const MAX_COLS: u8 = 8;
pub const MIN_ROWS: u8 = 2;
pub const MAX_ROWS: u8 = 12;
pub const MAX_PAGES: usize = 10;
pub const DEFAULT_COLS: u8 = 4;
pub const DEFAULT_ROWS: u8 = 6;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Arrangement {
    /// Bumped by the core on every save; phones compare it to their cache.
    pub version: u64,
    pub cols: u8,
    pub rows: u8,
    pub pages: Vec<Page>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Page {
    pub widgets: Vec<Widget>,
}

/// A control placed on a page. The same control may be placed more than once.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Widget {
    pub id: Uuid,
    pub control_id: Uuid,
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
}

impl Widget {
    fn cells(&self) -> impl Iterator<Item = (u8, u8)> + '_ {
        (self.row..self.row + self.height).flat_map(move |r| (self.col..self.col + self.width).map(move |c| (r, c)))
    }
}

impl Arrangement {
    pub fn empty(cols: u8, rows: u8) -> Self {
        Arrangement { version: 1, cols, rows, pages: vec![Page::default()] }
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
                self.pages[page].widgets.push(Widget { id: Uuid::new_v4(), control_id, col, row, width: w, height: h });
                return true;
            }
        }
        if self.pages.len() >= MAX_PAGES {
            return false;
        }
        self.pages.push(Page::default());
        self.pages.last_mut().unwrap().widgets.push(Widget { id: Uuid::new_v4(), control_id, col: 0, row: 0, width: w, height: h });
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

    /// Removes widgets whose control is not in `ids`. Returns whether any were removed.
    pub fn retain_controls(&mut self, ids: &HashSet<Uuid>) -> bool {
        let mut removed = false;
        for page in &mut self.pages {
            let before = page.widgets.len();
            page.widgets.retain(|w| ids.contains(&w.control_id));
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
        let mut ids = HashSet::new();
        for (p, page) in self.pages.iter().enumerate() {
            let mut cells = HashSet::new();
            for w in &page.widgets {
                if !ids.insert(w.id) {
                    return Err(ArrangementError::DuplicateId(w.id));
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
        Widget { id: Uuid::new_v4(), control_id: Uuid::new_v4(), col, row, width, height }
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
        assert!(a.retain_controls(&HashSet::from([keep.control_id])));
        assert_eq!(a.pages[0].widgets, vec![keep]);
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

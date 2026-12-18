use std::num::NonZeroUsize;

/// At least one.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Several<T> {
    first: T,
    rest: Vec<T>,
}

impl<T> Several<T> {
    pub fn of(items: impl IntoIterator<Item = T>) -> Option<Self> {
        let mut items = items.into_iter();
        let first = items.next()?;
        Some(Self {
            first,
            rest: items.collect(),
        })
    }

    pub fn count(&self) -> NonZeroUsize {
        NonZeroUsize::MIN.saturating_add(self.rest.len())
    }

    pub fn iter(&self) -> impl Iterator<Item = &T> {
        std::iter::once(&self.first).chain(&self.rest)
    }

    pub fn into_vec(self) -> Vec<T> {
        let mut all = Vec::with_capacity(self.rest.len() + 1);
        all.push(self.first);
        all.extend(self.rest);
        all
    }
}

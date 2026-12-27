//! quiche's QPACK (Tools/test-data fetch quiche) without the rest of quiche, whose build makes BoringSSL: its module, and the two items of `quiche::h3`
//! that it uses, which are quiche's word for word. It has no dynamic table.

/// (quiche's go to `log`, which is off in a release unless a logger asks for them.)
macro_rules! trace { ($($arguments:tt)*) => { let _ = format_args!($($arguments)*); } }

#[allow(dead_code, unused_imports)]
#[path = "../../../TestData/quiche/src/h3/qpack/mod.rs"]
pub mod qpack;

pub trait NameValue {
    fn name(&self) -> &[u8];
    fn value(&self) -> &[u8];
}

impl<N: AsRef<[u8]>, V: AsRef<[u8]>> NameValue for (N, V) {
    fn name(&self) -> &[u8] { self.0.as_ref() }
    fn value(&self) -> &[u8] { self.1.as_ref() }
}

pub struct Header(Vec<u8>, Vec<u8>);

impl Header {
    pub fn new(name: &[u8], value: &[u8]) -> Self { Self(name.to_vec(), value.to_vec()) }
}

impl NameValue for Header {
    fn name(&self) -> &[u8] { &self.0 }
    fn value(&self) -> &[u8] { &self.1 }
}

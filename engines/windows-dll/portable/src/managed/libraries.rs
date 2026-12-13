//! Bind a caller's MemberRefs to explicitly approved, stateless IL images.
//! No probing of a .NET installation, GAC or filesystem is permitted.
use super::{metadata::Image, Kind, Signature};
use anyhow::{ensure, Context, Result};
use std::collections::HashSet;

fn scalar(kind: &Kind) -> bool {
    matches!(
        kind,
        Kind::Bool | Kind::Int | Kind::Char | Kind::Text | Kind::Bytes
    )
}

impl Image {
    fn public_method(&self, owner: &str, name: &str, signature: &Signature) -> Result<usize> {
        ensure!(
            !signature.instance
                && signature.args.iter().all(scalar)
                && (signature.ret == Kind::Void || scalar(&signature.ret))
                && !name.starts_with('.')
                && !owner.starts_with("System.")
                && !owner.starts_with("Microsoft."),
            "unsupported managed dependency signature"
        );
        let mut types = self
            .public_types
            .iter()
            .filter(|(_, class)| *class == owner);
        let (&id, _) = types
            .next()
            .context("missing public managed dependency type")?;
        ensure!(types.next().is_none(), "ambiguous managed dependency type");
        let mut methods = self
            .methods
            .iter()
            .enumerate()
            .filter_map(|(index, method)| {
                let m = method.as_ref()?;
                (m.public && m.owner == id && m.name == name && &m.sig == signature)
                    .then_some(0x0600_0001 + index)
            });
        let id = methods
            .next()
            .context("missing public managed dependency method")?;
        ensure!(
            methods.next().is_none(),
            "ambiguous managed dependency method"
        );
        Ok(id)
    }

    pub(super) fn link(&mut self, file: &str, libraries: Vec<(String, Vec<u8>)>) -> Result<()> {
        let mut used = HashSet::from([file.to_ascii_lowercase()]);
        if let Some(main) = &self.identity {
            used.insert(format!("{}.dll", main.name));
        }
        for (path, data) in libraries {
            let path = path.to_ascii_lowercase();
            let leaf = path.rsplit('/').next().unwrap_or_default();
            ensure!(
                crate::dependencies::valid(&path)
                    && used.insert(leaf.to_owned())
                    && !matches!(
                        leaf,
                        "mscorlib.dll"
                            | "netstandard.dll"
                            | "system.dll"
                            | "presentationframework.dll"
                    )
                    && !leaf.starts_with("system.")
                    && !leaf.starts_with("microsoft."),
                "invalid managed dependency path"
            );
            let library = Image::parse(&data)?;
            let identity = library
                .identity
                .as_ref()
                .context("unsupported managed dependency identity")?;
            ensure!(
                library.machine == self.machine && leaf == format!("{}.dll", identity.name),
                "managed dependency filename or machine mismatch"
            );
            // A peer may call private helpers within its own image, but it
            // cannot initialize global state or access the caller's fields.
            ensure!(
                library.initial.iter().all(Option::is_none)
                    && library
                        .methods
                        .iter()
                        .flatten()
                        .all(|method| method.name != ".cctor"
                            && method.code.iter().all(|op| !matches!(op.code, 0x7e..=0x80)
                                || (op.code == 0x7e && op.operand as u32 >> 24 == 10))),
                "managed dependency must be stateless"
            );
            let mut matched = false;
            for member in self.external.iter_mut().flatten() {
                let Some(reference) = &member.assembly else {
                    continue;
                };
                if reference.name != identity.name {
                    continue;
                }
                ensure!(reference == identity, "managed dependency version mismatch");
                let method = library.public_method(
                    &member.owner,
                    &member.name,
                    member
                        .sig
                        .as_ref()
                        .context("unsupported managed dependency member")?,
                )?;
                member.target = Some((self.libraries.len(), method));
                matched = true;
            }
            ensure!(matched, "unreferenced managed dependency");
            self.libraries.push(library);
        }
        Ok(())
    }
}

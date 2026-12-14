# Version policy (system-wide)

pi reads this file in every session, for every project mounted into the
sandbox. It applies whenever you install or add a dependency, runtime, or
tool — npm packages, language runtimes, CLIs, anything.

- **Prefer LTS.** When choosing a version, always prefer the newest LTS
  release. Fall back to a non-LTS version only when the tool has no LTS
  release at all.
- **Tools without an LTS concept** (most npm/PyPI/cargo packages): use the
  latest stable release and pin it exactly (`pkg@x.y.z`), avoiding
  pre-release dist-tags (alpha/beta/rc/next/canary) unless the task
  explicitly requires one.
- **Respect existing pins first.** A project's lockfile, `.tool-versions`,
  `engines` field, or `.nvmrc` wins over "newest LTS": follow the pin, don't
  upgrade it unless asked.
- **Pin exactly.** Prefer exact versions over `latest` or floating ranges
  whenever reproducibility matters.
- **Runtimes here are asdf-managed.** Install with `asdf install <tool>
  <version>` and select per-project with `.tool-versions`; installed
  versions persist on the `pi-asdf` volume.
- **OS packages:** prefer distro-stable (apt) versions over upstream
  bleeding-edge builds.
- If a task genuinely requires a non-LTS or pre-release version, say so
  explicitly — and still pin it exactly.

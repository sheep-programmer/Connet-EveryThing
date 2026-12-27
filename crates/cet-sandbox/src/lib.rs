//! T1 interpreter: only the explicitly enabled `cet` buffer ABI; no WASI or ambient I/O.
mod engine;
mod native;
use anyhow::{Context, Result, ensure};
use cet_api::{
    WASM_MAX_ABI_COPY_BYTES, WASM_MAX_ARTIFACT_BYTES, WASM_MAX_INPUT_BYTES,
    WASM_MAX_INPUT_PATH_BYTES, WASM_MAX_INPUT_PATH_COMPONENTS, WASM_MAX_INPUT_TOTAL_BYTES,
    WASM_MAX_INPUTS, WasmJobSpec,
};
#[cfg(target_os = "linux")]
pub use engine::bwrap_command;
#[cfg(target_os = "macos")]
pub use engine::macos_command;
pub use engine::{
    ENGINE_SANDBOX_NAME, EngineSandboxSpec, STORE_MOUNT, WORK_MOUNT, bwrap_args,
    engine_sandbox_supported, seatbelt_profile, validate as validate_engine_sandbox,
};
#[cfg(target_os = "macos")]
pub use native::EngineGuard;
#[cfg(target_os = "macos")]
pub(crate) use native::helper_path;
pub use native::{
    NativeOutput, NativeProgress, NativeSupport, execute_native, isolation_tiers, native_support,
    validate_native,
};
use std::{
    collections::BTreeSet,
    path::{Component, Path},
};
use wasmi::{Caller, Config, Engine, Extern, Linker, Memory, Module, Store, StoreLimitsBuilder};

pub const MAX_WAT_BYTES: usize = 64 * 1024;
pub const MAX_FUEL: u64 = 10_000_000;
pub const MAX_MEMORY_MB: u32 = 64;
const MAX_TABLE_ELEMENTS: usize = 1024;
pub const CET_HOST_MODULE: &str = "cet";
pub const CET_MEMORY_EXPORT: &str = "memory";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WasmExecution {
    pub value: i64,
    pub artifact: Vec<u8>,
}

struct HostState {
    limits: wasmi::StoreLimits,
    inputs: Vec<Vec<u8>>,
    artifact: Vec<u8>,
    artifact_limit: usize,
}

pub fn validate(spec: &WasmJobSpec) -> Result<()> {
    ensure!(spec.module.len() <= MAX_WAT_BYTES, "WAT exceeds 64 KiB");
    ensure!(
        (1..=MAX_FUEL).contains(&spec.fuel),
        "fuel must be 1..10000000"
    );
    ensure!(
        (1..=MAX_MEMORY_MB).contains(&spec.memory_mb),
        "memory must be 1..64 MiB"
    );
    ensure!(
        !spec.export.is_empty()
            && spec.export.len() <= 80
            && !spec.export.contains('\0')
            && !spec.export.chars().any(char::is_control),
        "invalid export"
    );
    ensure!(spec.inputs.len() <= WASM_MAX_INPUTS, "too many WASM inputs");
    let mut input_total = 0u64;
    let mut paths = BTreeSet::new();
    for input in &spec.inputs {
        ensure!(
            !input.path.is_empty()
                && input.path.len() <= WASM_MAX_INPUT_PATH_BYTES
                && !input.path.contains(['\\', ':', '\0'])
                && !input.path.chars().any(char::is_control)
                && input.path.split('/').count() <= WASM_MAX_INPUT_PATH_COMPONENTS
                && input
                    .path
                    .split('/')
                    .all(|part| !part.is_empty() && part != "." && part != ".."),
            "invalid WASM input path"
        );
        ensure!(
            Path::new(&input.path)
                .components()
                .all(|part| matches!(part, Component::Normal(_))),
            "WASM input path must be relative"
        );
        ensure!(
            paths.insert(input.path.as_str()),
            "duplicate WASM input path"
        );
        ensure!(
            (1..=WASM_MAX_INPUT_BYTES).contains(&input.max_bytes),
            "WASM input max_bytes must be 1..1048576"
        );
        input_total = input_total
            .checked_add(u64::from(input.max_bytes))
            .context("WASM input quota overflow")?;
    }
    ensure!(
        input_total <= WASM_MAX_INPUT_TOTAL_BYTES,
        "WASM declared input total exceeds 4 MiB"
    );
    ensure!(
        spec.artifact_limit_bytes <= WASM_MAX_ARTIFACT_BYTES,
        "WASM artifact limit exceeds 1 MiB"
    );
    Ok(())
}

pub fn execute(spec: &WasmJobSpec) -> Result<i64> {
    ensure!(
        spec.inputs.is_empty() && spec.artifact_limit_bytes == 0,
        "file I/O requires execute_with_inputs"
    );
    Ok(execute_with_inputs(spec, Vec::new())?.value)
}

/// Executes a module with only the explicitly staged bytes and artifact quota.
/// The returned artifact is owned by this call and is discarded on every error.
pub fn execute_with_inputs(spec: &WasmJobSpec, inputs: Vec<Vec<u8>>) -> Result<WasmExecution> {
    validate(spec)?;
    ensure!(
        inputs.len() == spec.inputs.len(),
        "staged WASM input count does not match declaration"
    );
    let mut actual_total = 0u64;
    for (input, declaration) in inputs.iter().zip(&spec.inputs) {
        ensure!(
            input.len() <= declaration.max_bytes as usize,
            "staged WASM input exceeds declaration"
        );
        actual_total = actual_total
            .checked_add(input.len() as u64)
            .context("WASM input quota overflow")?;
    }
    ensure!(
        actual_total <= WASM_MAX_INPUT_TOTAL_BYTES,
        "WASM input total exceeds 4 MiB"
    );
    let mut config = Config::default();
    config.consume_fuel(true);
    let engine = Engine::new(&config);
    let module = Module::new(&engine, &spec.module)?;
    for import in module.imports() {
        let enabled = match import.name() {
            "input_len" | "input_read" => !spec.inputs.is_empty(),
            "artifact_len" | "artifact_write" => spec.artifact_limit_bytes > 0,
            _ => false,
        };
        ensure!(
            import.module() == CET_HOST_MODULE && enabled,
            "host import is forbidden or its cet capability is not declared"
        );
    }
    let limits = StoreLimitsBuilder::new()
        .memory_size(spec.memory_mb as usize * 1024 * 1024)
        .memories(1)
        .tables(1)
        .table_elements(MAX_TABLE_ELEMENTS)
        .instances(1)
        .trap_on_grow_failure(true)
        .build();
    let artifact_limit = spec.artifact_limit_bytes as usize;
    let mut store = Store::new(
        &engine,
        HostState {
            limits,
            inputs,
            artifact: Vec::new(),
            artifact_limit,
        },
    );
    store.limiter(|state| &mut state.limits);
    store.set_fuel(spec.fuel)?;
    let mut linker = Linker::new(&engine);
    if !spec.inputs.is_empty() {
        linker.func_wrap(CET_HOST_MODULE, "input_len", host_input_len)?;
        linker.func_wrap(CET_HOST_MODULE, "input_read", host_input_read)?;
    }
    if artifact_limit > 0 {
        linker.func_wrap(CET_HOST_MODULE, "artifact_len", host_artifact_len)?;
        linker.func_wrap(CET_HOST_MODULE, "artifact_write", host_artifact_write)?;
    }
    let instance = linker.instantiate(&mut store, &module)?.start(&mut store)?;
    let value = instance
        .get_typed_func::<(), i64>(&store, &spec.export)?
        .call(&mut store, ())?;
    let artifact = store.into_data().artifact;
    Ok(WasmExecution { value, artifact })
}

fn caller_memory(caller: &Caller<'_, HostState>) -> std::result::Result<Memory, wasmi::Error> {
    caller
        .get_export(CET_MEMORY_EXPORT)
        .and_then(Extern::into_memory)
        .ok_or_else(|| wasmi::Error::new("cet ABI requires an exported memory named memory"))
}

fn nonnegative(value: i32, name: &str) -> std::result::Result<usize, wasmi::Error> {
    usize::try_from(value)
        .map_err(|_| wasmi::Error::new(format!("cet ABI {name} must be non-negative")))
}

// Meter host work too: a loop must not amplify one instruction into unlimited
// copying. The additional cost is one fuel unit per call plus one per byte.
fn charge(
    caller: &mut Caller<'_, HostState>,
    bytes: usize,
) -> std::result::Result<(), wasmi::Error> {
    let remaining = caller
        .get_fuel()?
        .checked_sub(bytes as u64 + 1)
        .ok_or_else(|| wasmi::Error::new("cet ABI fuel exhausted"))?;
    caller.set_fuel(remaining)
}

fn host_input_len(
    mut caller: Caller<'_, HostState>,
    index: i32,
) -> std::result::Result<i32, wasmi::Error> {
    let index = nonnegative(index, "input index")?;
    charge(&mut caller, 0)?;
    let input = caller
        .data()
        .inputs
        .get(index)
        .ok_or_else(|| wasmi::Error::new("cet ABI input index is out of range"))?;
    i32::try_from(input.len()).map_err(|_| wasmi::Error::new("cet ABI input is too large"))
}

fn host_input_read(
    mut caller: Caller<'_, HostState>,
    index: i32,
    offset: i32,
    dst: i32,
    len: i32,
) -> std::result::Result<i32, wasmi::Error> {
    let index = nonnegative(index, "input index")?;
    let offset = nonnegative(offset, "input offset")?;
    let dst = nonnegative(dst, "input destination")?;
    let len = nonnegative(len, "input length")?;
    if len > WASM_MAX_ABI_COPY_BYTES as usize {
        return Err(wasmi::Error::new("cet ABI read exceeds 64 KiB"));
    }
    charge(&mut caller, len)?;
    let memory = caller_memory(&caller)?;
    let (memory, state) = memory.data_and_store_mut(&mut caller);
    let input = state
        .inputs
        .get(index)
        .ok_or_else(|| wasmi::Error::new("cet ABI input index is out of range"))?;
    let end = offset
        .checked_add(len)
        .ok_or_else(|| wasmi::Error::new("cet ABI input range overflow"))?;
    let source = input
        .get(offset..end)
        .ok_or_else(|| wasmi::Error::new("cet ABI input range is out of bounds"))?;
    let dst_end = dst
        .checked_add(len)
        .ok_or_else(|| wasmi::Error::new("cet ABI destination overflow"))?;
    memory
        .get_mut(dst..dst_end)
        .ok_or_else(|| wasmi::Error::new("cet ABI memory write is out of bounds"))?
        .copy_from_slice(source);
    Ok(i32::try_from(len).expect("64 KiB fits in i32"))
}

fn host_artifact_len(mut caller: Caller<'_, HostState>) -> std::result::Result<i32, wasmi::Error> {
    charge(&mut caller, 0)?;
    i32::try_from(caller.data().artifact.len())
        .map_err(|_| wasmi::Error::new("cet ABI artifact is too large"))
}

fn host_artifact_write(
    mut caller: Caller<'_, HostState>,
    src: i32,
    len: i32,
) -> std::result::Result<i32, wasmi::Error> {
    let src = nonnegative(src, "artifact source")?;
    let len = nonnegative(len, "artifact length")?;
    if len > WASM_MAX_ABI_COPY_BYTES as usize {
        return Err(wasmi::Error::new("cet ABI write exceeds 64 KiB"));
    }
    let next = caller
        .data()
        .artifact
        .len()
        .checked_add(len)
        .ok_or_else(|| wasmi::Error::new("cet ABI artifact size overflow"))?;
    if next > caller.data().artifact_limit {
        return Err(wasmi::Error::new("cet ABI artifact quota exceeded"));
    }
    charge(&mut caller, len)?;
    let memory = caller_memory(&caller)?;
    let (memory, state) = memory.data_and_store_mut(&mut caller);
    let end = src
        .checked_add(len)
        .ok_or_else(|| wasmi::Error::new("cet ABI source overflow"))?;
    let bytes = memory
        .get(src..end)
        .ok_or_else(|| wasmi::Error::new("cet ABI memory read is out of bounds"))?;
    state
        .artifact
        .try_reserve_exact(len)
        .map_err(|_| wasmi::Error::new("cet ABI artifact allocation failed"))?;
    state.artifact.extend_from_slice(bytes);
    Ok(i32::try_from(len).expect("64 KiB fits in i32"))
}

#[cfg(test)]
mod tests {
    use super::*;
    fn spec(module: &str) -> WasmJobSpec {
        WasmJobSpec {
            module: module.into(),
            export: "run".into(),
            fuel: 10000,
            memory_mb: 1,
            inputs: vec![],
            artifact_limit_bytes: 0,
        }
    }
    #[test]
    fn computes_real_result() {
        assert_eq!(
            execute(&spec(
                "(module (func (export \"run\") (result i64) i64.const 6 i64.const 7 i64.mul))"
            ))
            .unwrap(),
            42
        );
    }
    #[test]
    fn fuel_import_memory_and_signature_limits() {
        for wat in [
            "(module (func (export \"run\") (result i64) (loop br 0) i64.const 0))",
            "(module (import \"host\" \"read\" (func)))",
            "(module (memory 32) (func (export \"run\") (result i64) i64.const 0))",
            "(module (func (export \"run\")))",
        ] {
            assert!(execute(&spec(wat)).is_err(), "{wat}");
        }
    }

    #[test]
    fn validates_resource_boundaries_before_compilation() {
        let mut too_small = spec("(module)");
        too_small.fuel = 0;
        assert!(validate(&too_small).is_err());
        too_small.fuel = MAX_FUEL + 1;
        assert!(validate(&too_small).is_err());
        too_small.fuel = 1;
        too_small.memory_mb = 0;
        assert!(validate(&too_small).is_err());
        too_small.memory_mb = MAX_MEMORY_MB + 1;
        assert!(validate(&too_small).is_err());

        let mut too_large = spec("(module)");
        too_large.module = "x".repeat(MAX_WAT_BYTES + 1);
        assert!(validate(&too_large).is_err());

        let mut invalid_export = spec("(module)");
        invalid_export.export = "run\n".into();
        assert!(validate(&invalid_export).is_err());

        let mut invalid_io = spec("(module)");
        invalid_io.artifact_limit_bytes = WASM_MAX_ARTIFACT_BYTES + 1;
        assert!(validate(&invalid_io).is_err());
        invalid_io.artifact_limit_bytes = 0;
        invalid_io.inputs = vec![cet_api::WasmInputSpec {
            path: "input.bin".into(),
            max_bytes: 0,
        }];
        assert!(validate(&invalid_io).is_err());
        invalid_io.inputs = (0..=WASM_MAX_INPUTS)
            .map(|index| cet_api::WasmInputSpec {
                path: format!("input-{index}.bin"),
                max_bytes: 1,
            })
            .collect();
        assert!(validate(&invalid_io).is_err());
    }

    #[test]
    fn memory_growth_and_table_limits_trap() {
        let memory_growth = spec(
            "(module
                (memory 16 17)
                (func (export \"run\") (result i64)
                    i32.const 1
                    memory.grow
                    drop
                    i64.const 7))",
        );
        assert!(execute(&memory_growth).is_err());

        let table_growth = spec(
            "(module
                (table 1025 funcref)
                (func (export \"run\") (result i64) i64.const 7))",
        );
        assert!(execute(&table_growth).is_err());
    }

    #[test]
    fn invalid_wat_and_export_types_fail_without_partial_execution() {
        assert!(execute(&spec("(module (func")).is_err());
        assert!(
            execute(&spec(
                "(module (func (export \"run\") (result i32) i32.const 1))"
            ))
            .is_err()
        );
        assert!(
            execute(&spec(
                "(module (func (export \"other\") (result i64) i64.const 1))"
            ))
            .is_err()
        );
    }

    fn io_spec(module: &str, artifact_limit_bytes: u32) -> WasmJobSpec {
        WasmJobSpec {
            module: module.into(),
            export: "run".into(),
            fuel: 100_000,
            memory_mb: 1,
            inputs: vec![cet_api::WasmInputSpec {
                path: "input.bin".into(),
                max_bytes: 64,
            }],
            artifact_limit_bytes,
        }
    }

    const COPY_INPUT: &str = r#"
        (module
            (import "cet" "input_len" (func $input_len (param i32) (result i32)))
            (import "cet" "input_read" (func $input_read
                (param i32 i32 i32 i32) (result i32)))
            (import "cet" "artifact_len" (func $artifact_len (result i32)))
            (import "cet" "artifact_write" (func $artifact_write
                (param i32 i32) (result i32)))
            (memory (export "memory") 1)
            (func (export "run") (result i64)
                i32.const 0
                call $input_len
                drop
                i32.const 0
                i32.const 0
                i32.const 0
                i32.const 3
                call $input_read
                drop
                call $artifact_len
                drop
                i32.const 0
                i32.const 3
                call $artifact_write
                drop
                i64.const 42))
    "#;

    #[test]
    fn cet_abi_reads_declared_input_and_returns_artifact() {
        let result = execute_with_inputs(&io_spec(COPY_INPUT, 3), vec![b"abc".to_vec()]).unwrap();
        assert_eq!(result.value, 42);
        assert_eq!(result.artifact, b"abc");
    }

    #[test]
    fn cet_abi_rejects_undeclared_capabilities_and_bounds() {
        let mut undeclared = spec(
            r#"(module
                (import "cet" "input_len" (func (param i32) (result i32)))
                (func (export "run") (result i64) i64.const 1))"#,
        );
        assert!(execute(&undeclared).is_err());
        undeclared = spec(
            r#"(module
                (import "wasi_snapshot_preview1" "fd_read" (func))
                (func (export "run") (result i64) i64.const 1))"#,
        );
        assert!(execute(&undeclared).is_err());

        let out_of_bounds = io_spec(
            &COPY_INPUT.replace(
                "i32.const 3\n                call $input_read",
                "i32.const 4\n                call $input_read",
            ),
            4,
        );
        assert!(execute_with_inputs(&out_of_bounds, vec![b"abc".to_vec()]).is_err());

        let too_large_artifact = io_spec(COPY_INPUT, 2);
        assert!(execute_with_inputs(&too_large_artifact, vec![b"abc".to_vec()]).is_err());
    }

    #[test]
    fn cet_abi_requires_exported_memory_and_validates_paths() {
        let no_memory = io_spec(
            r#"(module
                (import "cet" "input_read" (func (param i32 i32 i32 i32) (result i32)))
                (func (export "run") (result i64)
                    i32.const 0 i32.const 0 i32.const 0 i32.const 1 call 0 drop i64.const 1))"#,
            0,
        );
        assert!(execute_with_inputs(&no_memory, vec![b"x".to_vec()]).is_err());

        for path in ["../x", "/x", "a//b", "a/./b", "a\\b", "a:b"] {
            let mut invalid = spec("(module)");
            invalid.inputs = vec![cet_api::WasmInputSpec {
                path: path.into(),
                max_bytes: 1,
            }];
            assert!(validate(&invalid).is_err(), "{path}");
        }
    }
}

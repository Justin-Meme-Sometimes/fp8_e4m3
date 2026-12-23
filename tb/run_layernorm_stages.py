"""Build fp8_layernorm with Verilator and run the cocotb stage-by-stage test.

    .venv/bin/python tb/run_layernorm_stages.py
"""

from pathlib import Path

from cocotb.runner import get_runner

TB = Path(__file__).resolve().parent
ROOT = TB.parent


def main():
    runner = get_runner("verilator")
    runner.build(
        sources=[ROOT / "src" / "layernorm.sv"],
        hdl_toplevel="fp8_layernorm",
        build_dir=TB / "sim_build_layernorm",
        build_args=["--public-flat-rw", "-Wno-fatal", "-Wno-lint", "-Wno-style"],
        waves=True,
        always=True,
    )
    runner.test(
        hdl_toplevel="fp8_layernorm",
        test_module="test_layernorm_stages",
        test_dir=TB,
        build_dir=TB / "sim_build_layernorm",
        waves=True,
    )


if __name__ == "__main__":
    main()

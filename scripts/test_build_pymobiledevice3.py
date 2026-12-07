from pathlib import Path
import unittest

import build_pymobiledevice3 as builder


class PipInstallArgsTests(unittest.TestCase):
    def test_macos_x86_64_pins_cryptography_binary_wheel(self):
        args = builder.pip_install_args(
            Path("/venv/bin/python"),
            platform_name="darwin",
            machine="x86_64",
        )
        self.assertEqual(
            args,
            [
                Path("/venv/bin/python"),
                "-m",
                "pip",
                "install",
                "--disable-pip-version-check",
                "--only-binary",
                "cryptography",
                f"pymobiledevice3=={builder.CLI_VERSION}",
                f"pyinstaller=={builder.PYINSTALLER_VERSION}",
                builder.MACOS_X86_64_CRYPTOGRAPHY_CONSTRAINT,
            ],
        )

    def test_macos_arm64_requires_cryptography_binary_without_upper_cap(self):
        args = builder.pip_install_args(
            Path("/venv/bin/python"),
            platform_name="darwin",
            machine="arm64",
        )
        self.assertIn("--only-binary", args)
        self.assertIn("cryptography", args)
        self.assertNotIn(builder.MACOS_X86_64_CRYPTOGRAPHY_CONSTRAINT, args)

    def test_windows_uses_base_install_args(self):
        args = builder.pip_install_args(
            Path("C:/venv/Scripts/python.exe"),
            platform_name="win32",
            machine="AMD64",
        )
        self.assertNotIn("--only-binary", args)
        self.assertNotIn(builder.MACOS_X86_64_CRYPTOGRAPHY_CONSTRAINT, args)


if __name__ == "__main__":
    unittest.main()

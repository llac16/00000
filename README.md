# Gentoo installer

Interactive Gentoo install for 64-bit Intel/AMD PCs (UEFI or BIOS).

**It erases the whole disk you choose. No dual boot. Secure Boot must be off.**

1. Boot a Gentoo live USB (the LiveGUI image is easiest) and connect to the internet.
2. Run:

       git clone https://github.com/llac16/GI.git
       cd GI
       sudo bash gentoo-install.sh

3. Set up your choices in the main menu, choose Install, then wait for "Done!" and `reboot`.

If it stops with an error: `sudo bash gentoo-install.sh --resume`

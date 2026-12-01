# guestfish script for vm/build-disk.sh, which replaces @ID@ with the
# deployment ID. Layout (the contract for the Installer):
#   p1  ESP, 512 MiB FAT32, label "ESP"
#   p2  Btrfs, label "voidroot": deploy/<id> (subvolume), @var, @home
run
part-init /dev/sda gpt
# 512-byte sectors: p1 is 1 MiB to 513 MiB, p2 takes the rest.
part-add /dev/sda primary 2048 1050623
part-add /dev/sda primary 1050624 -2048
part-set-gpt-type /dev/sda 1 C12A7328-F81F-11D2-BA4B-00A0C93EC93B
mkfs vfat /dev/sda1 label:ESP
mkfs-btrfs /dev/sda2 label:voidroot

mount /dev/sda2 /
mkdir /deploy
btrfs-subvolume-create /deploy/@ID@
btrfs-subvolume-create /@var
btrfs-subvolume-create /@home
tar-in /work/vm/rootfs.tar /deploy/@ID@ xattrs:true acls:true
mkdir-p /@var/lib/void
write /@var/lib/void/current "@ID@\n"
# Test-only: void-grub adds these to every entry, so kernel messages reach
# the serial log, also after an update.
write /@var/lib/void/kernel-args "console=tty0 console=ttyS0,115200\n"
mkdir /@home/void
tar-in /work/vm/home.tar /@home/void xattrs:true acls:true
chown 1000 1000 /@home/void
@UPDATE@
umount-all

# Install GRUB with the image's own grub-install, from inside the deployment.
# --removable puts it at EFI/BOOT/BOOTX64.EFI, so no NVRAM entry is needed.
mount-options subvol=deploy/@ID@ /dev/sda2 /
mount /dev/sda1 /boot/efi
command "grub-install --target=x86_64-efi --efi-directory=/boot/efi --boot-directory=/boot/efi --removable --no-nvram"
umount-all
sync
vfs-uuid /dev/sda2

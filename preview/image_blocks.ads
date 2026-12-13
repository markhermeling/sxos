with Interfaces;
with Bytes;

--  Block reads (and, opened writable, writes) on a disk-image file: the
--  host's stand-in for the SD card, to run the real Fat32 code over.
package Image_Blocks is
   procedure Open (Path : String; Writable : Boolean := False);
   procedure Read_Blocks
     (LBA : Interfaces.Unsigned_32; Data : out Bytes.Byte_Array; Ok : out Boolean);
   procedure Write_Blocks
     (LBA : Interfaces.Unsigned_32; Data : Bytes.Byte_Array; Ok : out Boolean);
end Image_Blocks;

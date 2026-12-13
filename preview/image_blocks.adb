with GNAT.OS_Lib; use GNAT.OS_Lib;

package body Image_Blocks is
   FD : File_Descriptor := Invalid_FD;

   procedure Open (Path : String; Writable : Boolean := False) is
   begin
      FD := (if Writable then Open_Read_Write (Path, Binary)
             else Open_Read (Path, Binary));
      if FD = Invalid_FD then
         raise Program_Error with "cannot open " & Path;
      end if;
   end Open;

   procedure Read_Blocks
     (LBA : Interfaces.Unsigned_32; Data : out Bytes.Byte_Array; Ok : out Boolean)
   is
      N : Integer;
   begin
      Data := (others => 0);
      Lseek (FD, Long_Integer (LBA) * 512, Seek_Set);
      N := Read (FD, Data'Address, Data'Length);
      Ok := N = Data'Length;
   end Read_Blocks;

   procedure Write_Blocks
     (LBA : Interfaces.Unsigned_32; Data : Bytes.Byte_Array; Ok : out Boolean)
   is
      N : Integer;
   begin
      Lseek (FD, Long_Integer (LBA) * 512, Seek_Set);
      N := Write (FD, Data'Address, Data'Length);
      Ok := N = Data'Length;
   end Write_Blocks;
end Image_Blocks;

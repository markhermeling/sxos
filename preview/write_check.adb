--  Exercise Fat32.Writing over a disk image, one operation per run (so each
--  run mounts what the last one left):
--
--    write_check IMAGE mkdir  DIR NAME
--    write_check IMAGE put    DIR NAME HOSTFILE [CHUNK]   append in CHUNK-byte pieces
--    write_check IMAGE rename DIR NAME NEW
--    write_check IMAGE delete DIR NAME
--
--  DIR is a path from the root ("" for the root).  tools/write_check.sh runs
--  a sequence of these and checks the image with fsck.fat and pyfatfs.
with Ada.Command_Line; use Ada.Command_Line;
with Ada.Directories;
with Ada.Streams.Stream_IO; use Ada.Streams;
with Ada.Text_IO; use Ada.Text_IO;

with Bytes;
with Fat32;
with Fat32.Writing;
with Image_Blocks;

procedure Write_Check is
   package FS is new Fat32 (Image_Blocks.Read_Blocks);
   package W is new FS.Writing (Image_Blocks.Write_Blocks);
   use type FS.Mount_Status;

   V      : FS.Volume;
   Status : FS.Mount_Status;
   Dir, F : FS.File;
   Found  : Boolean;
   Ok     : Boolean := False;

   procedure Fail (Msg : String) is
   begin
      Put_Line ("write_check: " & Msg);
      Set_Exit_Status (Failure);
   end Fail;

   function Join (D, N : String) return String is
     (if D = "" then N else D & "/" & N);
begin
   if Argument_Count < 4 then
      Fail ("usage: write_check IMAGE OP DIR NAME ...");
      return;
   end if;
   Image_Blocks.Open (Argument (1), Writable => True);
   FS.Mount (V, Status);
   if Status /= FS.OK then
      Fail ("mount: " & Status'Image);
      return;
   end if;
   FS.Open (V, Argument (3), Dir, Found);
   if not Found or else not FS.Is_Directory (Dir) then
      Fail ("no directory " & Argument (3));
      return;
   end if;

   declare
      Op   : constant String := Argument (2);
      Name : constant String := Argument (4);
   begin
      if Op = "mkdir" then
         W.Make_Directory (V, Dir, Name, F, Ok);

      elsif Op = "put" then
         declare
            Host  : constant String := Argument (5);
            Chunk : constant Positive :=
              (if Argument_Count >= 6 then Positive'Value (Argument (6)) else 65536);
            Size  : constant Natural := Natural (Ada.Directories.Size (Host));
            Raw   : Stream_Element_Array (1 .. Stream_Element_Offset (Size));
            Last  : Stream_Element_Offset;
            In_F  : Stream_IO.File_Type;
            Pos   : Natural := 0;
         begin
            Stream_IO.Open (In_F, Stream_IO.In_File, Host);
            if Size > 0 then
               Stream_IO.Read (In_F, Raw, Last);
            end if;
            Stream_IO.Close (In_F);
            W.Create (V, Dir, Name, F, Ok);
            while Ok and then Pos < Size loop
               declare
                  N    : constant Natural := Natural'Min (Chunk, Size - Pos);
                  Part : Bytes.Byte_Array (1 .. N);
               begin
                  for K in Part'Range loop
                     Part (K) := Bytes.Byte (Raw (Stream_Element_Offset (Pos + K)));
                  end loop;
                  W.Append (V, F, Part, Ok);
                  Pos := Pos + N;
               end;
            end loop;
            if Ok then
               W.Finish (V, F, Ok);
            end if;
         end;

      elsif Op = "rename" then
         FS.Open (V, Join (Argument (3), Name), F, Found);
         if not Found then
            Fail ("no " & Name);
            return;
         end if;
         W.Rename (V, Dir, F, Argument (5), Ok);

      elsif Op = "delete" then
         FS.Open (V, Join (Argument (3), Name), F, Found);
         if not Found then
            Fail ("no " & Name);
            return;
         end if;
         W.Delete (V, F, Ok);

      else
         Fail ("unknown operation " & Op);
         return;
      end if;
   end;

   if not Ok then
      Fail (Argument (2) & " " & Argument (4) & " failed");
   end if;
end Write_Check;

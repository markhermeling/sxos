with Interfaces; use Interfaces;
with Bytes;

--  Writes on a mounted Fat32 volume: what a library sync needs, no more.
--  Create a file, append to it, give it its size, rename it within its
--  directory, delete it, and make a directory.  Long names are written as
--  VFAT entries with a generated, unique 8.3 alias.
--
--  Every change is written through at once, in an order that keeps the
--  volume consistent for every file that was there before: data first, then
--  the FAT chain (both copies), then the directory entry.  A cut in between
--  leaves at worst a lost chain or a stray entry for the file being written,
--  which fsck reclaims and a later sync deletes.  FSInfo's free-cluster count
--  is kept exact; it is written back at the end of each operation but Append
--  (so after a cut in an Append it may be off, which fsck only reports).
generic
   --  Write Data'Length / Block_Size consecutive blocks starting at LBA.
   --  Data'Length is always a positive multiple of Block_Size.
   with procedure Write_Blocks
     (LBA : Unsigned_32; Data : Bytes.Byte_Array; Ok : out Boolean);
package Fat32.Writing
  with SPARK_Mode => On
is
   --  A new, empty file named Name (UTF-8, one path component) in Dir.
   --  Fails if Dir already has an entry of that name (compared as Open
   --  does), if the name is not a valid long name, or on a full volume.
   procedure Create
     (V : in out Volume; Dir : File; Name : String; F : out File;
      Ok : out Boolean);

   --  Append Data at the end of F (a file from Create, or an existing one).
   --  The directory entry is not updated: call Finish when done.
   procedure Append
     (V : in out Volume; F : in out File; Data : Bytes.Byte_Array;
      Ok : out Boolean);

   --  Write F's first cluster and size into its directory entry.
   procedure Finish (V : in out Volume; F : File; Ok : out Boolean);

   --  Give F (an entry of Dir) the name New_Name.  The new entries are
   --  written before the old ones are removed.
   procedure Rename
     (V : in out Volume; Dir : File; F : in out File; New_Name : String;
      Ok : out Boolean);

   --  Remove F's entry and free its clusters.  A directory must be empty.
   procedure Delete (V : in out Volume; F : File; Ok : out Boolean);

   --  A new, empty directory Name in Parent.
   procedure Make_Directory
     (V : in out Volume; Parent : File; Name : String; D : out File;
      Ok : out Boolean);

end Fat32.Writing;

with UTF8;

package body Fat32.Writing
  with SPARK_Mode => On
is
   use type Bytes.Byte;
   use type Bytes.Byte_Array;

   Slots_Per_Block : constant := Block_Size / 32;
   Max_Units       : constant := 255;        --  UTF-16 units in a long name
   Max_Slots       : constant := 20;         --  long-name slots (13 units each)

   --  2026-01-01 00:00, as FAT stamps it: the reader has no clock.
   Stamp_Date : constant Unsigned_32 := Shift_Left (2026 - 1980, 9) or 16#21#;

   type Units_Array is array (1 .. Max_Slots * 13) of Unsigned_32;

   subtype Short_Name is Bytes.Byte_Array (0 .. 10);

   --------------------
   -- Little helpers --
   --------------------

   procedure Put16 (B : in out Sector; I : Natural; X : Unsigned_32)
     with Pre => I < Block_Size - 1
   is
   begin
      B (I)     := Bytes.Byte (X and 16#FF#);
      B (I + 1) := Bytes.Byte (Shift_Right (X, 8) and 16#FF#);
   end Put16;

   procedure Put32 (B : in out Sector; I : Natural; X : Unsigned_32)
     with Pre => I < Block_Size - 3
   is
   begin
      Put16 (B, I, X and 16#FFFF#);
      Put16 (B, I + 2, Shift_Right (X, 16));
   end Put32;

   function Get32 (B : Sector; I : Natural) return Unsigned_32 is
     (Unsigned_32 (B (I)) or Shift_Left (Unsigned_32 (B (I + 1)), 8)
      or Shift_Left (Unsigned_32 (B (I + 2)), 16)
      or Shift_Left (Unsigned_32 (B (I + 3)), 24))
     with Pre => I < Block_Size - 3;

   function Slots_Per_Cluster (V : Volume) return Unsigned_32 is
     (V.Per_Cluster * Slots_Per_Block);

   --  The block and byte offset of slot S of directory cluster C.
   function Slot_LBA (V : Volume; C, S : Unsigned_32) return Unsigned_32 is
     (Cluster_LBA (V, C) + S / Slots_Per_Block);

   function Slot_Offset (S : Unsigned_32) return Natural is
     (Natural (S mod Slots_Per_Block) * 32);

   ------------
   -- FSInfo --
   ------------

   --  The free-cluster count is read from FSInfo on the first write of a
   --  mount, kept up to date in V, and written back at the end of each
   --  operation (Save_Info).  An unknown or implausible count stays unknown.
   procedure Load_Info (V : in out Volume; Ok : out Boolean) is
   begin
      Ok := True;
      if V.Info_Loaded or else V.FSInfo_LBA = 0 then
         return;
      end if;
      Read_Blocks (V.FSInfo_LBA, V.Buf, Ok);
      if not Ok then
         return;
      end if;
      if Get32 (V.Buf, 0) = 16#4161_5252# and then Get32 (V.Buf, 484) = 16#6141_7272#
        and then Get32 (V.Buf, 488) <= V.Clusters
      then
         V.Free_Count := Get32 (V.Buf, 488);
      else
         V.Free_Count := 16#FFFF_FFFF#;
      end if;
      V.Info_Loaded := True;
   end Load_Info;

   procedure Save_Info (V : in out Volume; Ok : in out Boolean) is
      Write_Ok : Boolean;
   begin
      if not V.Info_Loaded or else V.FSInfo_LBA = 0 then
         return;
      end if;
      Read_Blocks (V.FSInfo_LBA, V.Buf, Write_Ok);
      if Write_Ok and then Get32 (V.Buf, 0) = 16#4161_5252#
        and then Get32 (V.Buf, 484) = 16#6141_7272#
      then
         Put32 (V.Buf, 488, V.Free_Count);
         Put32 (V.Buf, 492, V.Free_Hint);
         Write_Blocks (V.FSInfo_LBA, V.Buf, Write_Ok);
      end if;
      Ok := Ok and then Write_Ok;
   end Save_Info;

   ---------
   -- FAT --
   ---------

   --  Set cluster C's FAT entry to Value in every FAT copy, keeping the
   --  entry's reserved top four bits.
   procedure Set_Fat
     (V : in out Volume; C, Value : Unsigned_32; Ok : out Boolean)
   is
      Offset : constant Unsigned_32 := C * 4;
      Sec    : constant Unsigned_32 := Offset / Block_Size;
      I      : constant Natural := Natural (Offset mod Block_Size);
   begin
      Load_Info (V, Ok);
      if not Ok then
         return;
      end if;
      if not Valid (V, C) or else Sec >= V.Fat_Size then
         Ok := False;
         return;
      end if;
      if V.Fat_Start + Sec /= V.Fat_Cache_LBA then
         Read_Blocks (V.Fat_Start + Sec, V.Fat_Cache, Ok);
         if not Ok then
            V.Fat_Cache_LBA := Unsigned_32'Last;
            return;
         end if;
         V.Fat_Cache_LBA := V.Fat_Start + Sec;
      end if;
      Put32 (V.Fat_Cache, I,
             (Get32 (V.Fat_Cache, I) and 16#F000_0000#)
             or (Value and 16#0FFF_FFFF#));
      for K in 0 .. V.Fats - 1 loop
         Write_Blocks (V.Fat_Start + K * V.Fat_Size + Sec, V.Fat_Cache, Ok);
         exit when not Ok;
      end loop;
   end Set_Fat;

   --  Write zeros over cluster C.
   procedure Zero_Cluster (V : in out Volume; C : Unsigned_32; Ok : out Boolean) is
   begin
      V.Buf := (others => 0);
      Ok := True;
      for B in 0 .. V.Per_Cluster - 1 loop
         Write_Blocks (Cluster_LBA (V, C) + B, V.Buf, Ok);
         exit when not Ok;
      end loop;
   end Zero_Cluster;

   --  A free cluster, marked end of chain and linked after Prev (unless 0).
   procedure Allocate
     (V : in out Volume; Prev : Unsigned_32; C : out Unsigned_32;
      Ok : out Boolean)
   is
      Next : Unsigned_32;
   begin
      C := 0;
      Ok := False;
      for Step in 1 .. V.Clusters loop
         if not Valid (V, V.Free_Hint) then
            V.Free_Hint := 2;
         end if;
         Next_Cluster (V, V.Free_Hint, Next, Ok);
         if not Ok then
            return;
         end if;
         if Next = 0 then
            C := V.Free_Hint;
            exit;
         end if;
         V.Free_Hint := V.Free_Hint + 1;
         Ok := False;
      end loop;
      if C = 0 then
         Ok := False;          --  the volume is full
         return;
      end if;
      V.Free_Hint := C + 1;
      Set_Fat (V, C, 16#0FFF_FFFF#, Ok);
      if Ok and then V.Free_Count in 1 .. V.Clusters then
         V.Free_Count := V.Free_Count - 1;
      end if;
      if Ok and then Prev /= 0 then
         Set_Fat (V, Prev, C, Ok);
      end if;
   end Allocate;

   --  Return the chain starting at First to the free pool.
   procedure Free_Chain (V : in out Volume; First : Unsigned_32; Ok : out Boolean) is
      C    : Unsigned_32 := First;
      Next : Unsigned_32;
   begin
      Ok := True;
      for Step in 1 .. V.Clusters loop
         exit when not Valid (V, C);
         Next_Cluster (V, C, Next, Ok);
         exit when not Ok;
         Set_Fat (V, C, 0, Ok);
         exit when not Ok;
         if V.Free_Count < V.Clusters then
            V.Free_Count := V.Free_Count + 1;
         end if;
         if C < V.Free_Hint then
            V.Free_Hint := C;
         end if;
         exit when Next >= End_Of_Chain or else Next < 2;
         C := Next;
      end loop;
   end Free_Chain;

   -----------
   -- Names --
   -----------

   function Lower (C : Character) return Character is
     (if C in 'A' .. 'Z' then Character'Val (Character'Pos (C) + 32) else C);

   function Same_Name (A, B : String) return Boolean is
     (A'Length = B'Length
      and then (for all K in 0 .. A'Length - 1 =>
                  Lower (A (A'First + K)) = Lower (B (B'First + K))));

   --  Name as UTF-16 units; Count = 0 when it is not a valid long name.
   procedure To_Units (Name : String; U : out Units_Array; Count : out Natural) is
      P    : Positive;
      Code : UTF8.Code_Point;
      use type UTF8.Code_Point;
   begin
      U := (others => 0);
      Count := 0;
      if Name'Length = 0 or else Name'Last = Positive'Last
        or else Name = "." or else Name = ".."
        or else Name (Name'Last) = '.' or else Name (Name'Last) = ' '
      then
         return;
      end if;
      P := Name'First;
      while P <= Name'Last loop
         UTF8.Next_Code (Name, P, Code);
         if Code < 16#20# or else Code = UTF8.Replacement
           or else (Code < 16#80#
                    and then Character'Val (Natural (Code)) in
                      '/' | '\' | ':' | '*' | '?' | '"' | '<' | '>' | '|')
         then
            Count := 0;
            return;
         end if;
         if Code >= 16#1_0000# then
            if Count + 2 > Max_Units then
               Count := 0;
               return;
            end if;
            U (Count + 1) := 16#D800# + Unsigned_32 (Code - 16#1_0000#) / 1024;
            U (Count + 2) := 16#DC00# + Unsigned_32 (Code - 16#1_0000#) mod 1024;
            Count := Count + 2;
         else
            if Count + 1 > Max_Units then
               Count := 0;
               return;
            end if;
            U (Count + 1) := Unsigned_32 (Code);
            Count := Count + 1;
         end if;
      end loop;
   end To_Units;

   function Checksum (S : Short_Name) return Bytes.Byte is
      Sum : Bytes.Byte := 0;
   begin
      for K in S'Range loop
         Sum := Rotate_Right (Sum, 1) + S (K);
      end loop;
      return Sum;
   end Checksum;

   --  The alias for the Nth try: "SXS" and five hex digits, and up to three
   --  letters or digits of Name's extension.
   function Alias (Name : String; N : Unsigned_32) return Short_Name is
      Hex : constant String := "0123456789ABCDEF";
      S   : Short_Name := (others => 16#20#);
      Dot : Natural := 0;
      E   : Natural := 8;
   begin
      S (0) := Character'Pos ('S');
      S (1) := Character'Pos ('X');
      S (2) := Character'Pos ('S');
      for K in 0 .. 4 loop
         S (3 + K) := Character'Pos
           (Hex (Hex'First + Natural (Shift_Right (N, 4 * (4 - K)) and 16#F#)));
      end loop;
      for K in reverse Name'Range loop
         if Name (K) = '.' then
            Dot := K;
            exit;
         end if;
      end loop;
      if Dot /= 0 then
         for K in Dot + 1 .. Name'Last loop
            exit when E > 10;
            declare
               C : constant Character := Name (K);
            begin
               if C in 'a' .. 'z' then
                  S (E) := Character'Pos (C) - 32;
                  E := E + 1;
               elsif C in 'A' .. 'Z' | '0' .. '9' then
                  S (E) := Character'Pos (C);
                  E := E + 1;
               end if;
            end;
         end loop;
      end if;
      return S;
   end Alias;

   function Name_Hash (Name : String) return Unsigned_32 is
      H : Unsigned_32 := 16#811C_9DC5#;
   begin
      for C of Name loop
         H := (H xor Character'Pos (C)) * 16#0100_0193#;
      end loop;
      return H and 16#F_FFFF#;
   end Name_Hash;

   -----------------------
   -- Directory entries --
   -----------------------

   --  Does Dir hold an entry named Name (as Open compares)?
   procedure Name_Taken
     (V : in out Volume; Dir : File; Name : String; Taken : out Boolean;
      Ok : out Boolean)
   is
      Hit : Boolean := False;

      procedure Match (N : String; E : File; Stop : out Boolean) is
         pragma Unreferenced (E);
      begin
         Stop := Same_Name (N, Name);
         if Stop then
            Hit := True;
         end if;
      end Match;

      procedure Search is new Iterate (Match);
   begin
      Search (V, Dir, Ok);
      Taken := Hit;
   end Name_Taken;

   --  Does Dir hold a short entry (deleted or not) with exactly S?
   procedure Short_Taken
     (V : in out Volume; Dir : File; S : Short_Name; Taken : out Boolean;
      Ok : out Boolean)
   is
      C    : Unsigned_32 := Dir.First;
      Next : Unsigned_32;
   begin
      Taken := False;
      Ok := True;
      for Step in 1 .. V.Clusters loop
         if not Valid (V, C) then
            Ok := False;
            return;
         end if;
         for B in 0 .. V.Per_Cluster - 1 loop
            Read_Blocks (Cluster_LBA (V, C) + B, V.Buf, Ok);
            if not Ok then
               return;
            end if;
            for Slot in 0 .. Slots_Per_Block - 1 loop
               declare
                  I : constant Natural := Slot * 32;
               begin
                  if V.Buf (I) = 0 then
                     return;
                  end if;
                  if V.Buf (I + 11) /= 16#0F#
                    and then V.Buf (I .. I + 10) = S
                  then
                     Taken := True;
                     return;
                  end if;
               end;
            end loop;
         end loop;
         Next_Cluster (V, C, Next, Ok);
         if not Ok or else Next >= End_Of_Chain then
            return;
         end if;
         C := Next;
      end loop;
   end Short_Taken;

   --  A run of Need consecutive free slots in Dir, which may cross into the
   --  next cluster of its chain; Dir grows by zeroed clusters when it has
   --  no such run (a run of free slots at its end continues into them).
   procedure Find_Slots
     (V : in out Volume; Dir : File; Need : Unsigned_32;
      Cl : out Unsigned_32; Slot : out Unsigned_32; Ok : out Boolean)
   is
      C     : Unsigned_32 := Dir.First;
      Next  : Unsigned_32;
      Run   : Unsigned_32 := 0;
      Run_C : Unsigned_32 := 0;
      Run_S : Unsigned_32 := 0;
   begin
      Cl := 0;
      Slot := 0;
      Ok := True;
      for Step in 1 .. V.Clusters loop
         if not Valid (V, C) then
            Ok := False;
            return;
         end if;
         for B in 0 .. V.Per_Cluster - 1 loop
            Read_Blocks (Cluster_LBA (V, C) + B, V.Buf, Ok);
            if not Ok then
               return;
            end if;
            for S in 0 .. Slots_Per_Block - 1 loop
               if V.Buf (S * 32) = 0 or else V.Buf (S * 32) = 16#E5# then
                  if Run = 0 then
                     Run_C := C;
                     Run_S := B * Slots_Per_Block + Unsigned_32 (S);
                  end if;
                  Run := Run + 1;
                  if Run = Need then
                     Cl := Run_C;
                     Slot := Run_S;
                     return;
                  end if;
               else
                  Run := 0;
               end if;
            end loop;
         end loop;
         Next_Cluster (V, C, Next, Ok);
         if not Ok then
            return;
         end if;
         exit when Next >= End_Of_Chain;
         C := Next;
      end loop;
      --  No room: more clusters for the directory.
      while Run < Need loop
         Allocate (V, C, Next, Ok);
         if Ok then
            Zero_Cluster (V, Next, Ok);
         end if;
         if not Ok then
            return;
         end if;
         if Run = 0 then
            Run_C := Next;
            Run_S := 0;
         end if;
         Run := Run + Slots_Per_Cluster (V);
         C := Next;
      end loop;
      Cl := Run_C;
      Slot := Run_S;
   end Find_Slots;

   --  Slot S of cluster C, after one step: the next slot, following the
   --  directory's chain into its next cluster.
   procedure Step_Slot
     (V : in out Volume; C, S : in out Unsigned_32; Ok : out Boolean)
   is
      Next : Unsigned_32;
   begin
      Ok := True;
      S := S + 1;
      if S >= Slots_Per_Cluster (V) then
         Next_Cluster (V, C, Next, Ok);
         if Ok and then Valid (V, Next) then
            C := Next;
            S := 0;
         else
            Ok := False;
         end if;
      end if;
   end Step_Slot;

   --  Write Entry (32 bytes) into slot S of directory cluster C.
   procedure Put_Slot
     (V : in out Volume; C, S : Unsigned_32; Entry_Bytes : Bytes.Byte_Array;
      Ok : out Boolean)
     with Pre => Entry_Bytes'Length = 32
   is
      LBA : constant Unsigned_32 := Slot_LBA (V, C, S);
      I   : constant Natural := Slot_Offset (S);
   begin
      Read_Blocks (LBA, V.Buf, Ok);
      if Ok then
         V.Buf (I .. I + 31) := Entry_Bytes;
         Write_Blocks (LBA, V.Buf, Ok);
      end if;
   end Put_Slot;

   --  Mark F's Name_Slots slots deleted (0xE5), the long-name ones first.
   procedure Remove_Entries (V : in out Volume; F : File; Ok : out Boolean) is
      C : Unsigned_32 := F.Name_Cluster;
      S : Unsigned_32 := F.Name_Slot;
   begin
      Ok := F.Entry_Cluster /= 0 and then Valid (V, C);
      for K in 1 .. F.Name_Slots loop
         exit when not Ok;
         Read_Blocks (Slot_LBA (V, C, S), V.Buf, Ok);
         exit when not Ok;
         V.Buf (Slot_Offset (S)) := 16#E5#;
         Write_Blocks (Slot_LBA (V, C, S), V.Buf, Ok);
         if Ok and then K < F.Name_Slots then
            Step_Slot (V, C, S, Ok);
         end if;
      end loop;
   end Remove_Entries;

   --  The entries for Name (long-name slots and an 8.3 alias) in Dir, for a
   --  file or directory (Attr) starting at First with Size bytes.  F gets
   --  the resulting File.
   procedure Add_Entries
     (V     : in out Volume;
      Dir   : File;
      Name  : String;
      Attr  : Bytes.Byte;
      First : Unsigned_32;
      Size  : Unsigned_32;
      F     : out File;
      Ok    : out Boolean)
   is
      Offsets : constant array (1 .. 13) of Natural :=
        (1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30);
      U       : Units_Array;
      Count   : Natural;
      Lfn     : Unsigned_32;
      S       : Short_Name;
      Taken   : Boolean;
      Sum     : Bytes.Byte;
      Cl, Sl  : Unsigned_32;
      C, Pos  : Unsigned_32;
      E       : Bytes.Byte_Array (0 .. 31);
   begin
      F := Root (V);
      To_Units (Name, U, Count);
      Ok := Count > 0 and then Dir.Directory and then V.Mounted;
      if not Ok then
         return;
      end if;
      Name_Taken (V, Dir, Name, Taken, Ok);
      if not Ok or else Taken then
         Ok := False;
         return;
      end if;
      --  A unique alias: start from the name's hash, step on a collision.
      S := Alias (Name, Name_Hash (Name));
      for Try in Unsigned_32 range 0 .. 16#F_FFFF# loop
         S := Alias (Name, (Name_Hash (Name) + Try) and 16#F_FFFF#);
         Short_Taken (V, Dir, S, Taken, Ok);
         if not Ok then
            return;
         end if;
         exit when not Taken;
      end loop;
      if Taken then
         Ok := False;
         return;
      end if;
      Sum := Checksum (S);
      Lfn := Unsigned_32 ((Count + 12) / 13);
      Find_Slots (V, Dir, Lfn + 1, Cl, Sl, Ok);
      if not Ok then
         return;
      end if;

      --  Long-name slots, last part first.
      C := Cl;
      Pos := Sl;
      for K in 0 .. Lfn - 1 loop
         declare
            Ord : constant Unsigned_32 := Lfn - K;
         begin
            E := (others => 0);
            E (0) := Bytes.Byte (Ord) or (if K = 0 then 16#40# else 0);
            E (11) := 16#0F#;
            E (13) := Sum;
            for J in Offsets'Range loop
               declare
                  N : constant Natural := Natural (Ord - 1) * 13 + J;
                  X : constant Unsigned_32 :=
                    (if N <= Count then U (N)
                     elsif N = Count + 1 then 0
                     else 16#FFFF#);
               begin
                  E (Offsets (J))     := Bytes.Byte (X and 16#FF#);
                  E (Offsets (J) + 1) := Bytes.Byte (Shift_Right (X, 8));
               end;
            end loop;
         end;
         Put_Slot (V, C, Pos, E, Ok);
         if not Ok then
            return;
         end if;
         Step_Slot (V, C, Pos, Ok);
         if not Ok then
            return;
         end if;
      end loop;

      --  The short entry.
      E := (others => 0);
      E (0 .. 10) := S;
      E (11) := Attr;
      E (16) := Bytes.Byte (Stamp_Date and 16#FF#);
      E (17) := Bytes.Byte (Shift_Right (Stamp_Date, 8));
      E (18) := E (16);
      E (19) := E (17);
      E (20) := Bytes.Byte (Shift_Right (First, 16) and 16#FF#);
      E (21) := Bytes.Byte (Shift_Right (First, 24) and 16#FF#);
      E (24) := E (16);
      E (25) := E (17);
      E (26) := Bytes.Byte (First and 16#FF#);
      E (27) := Bytes.Byte (Shift_Right (First, 8) and 16#FF#);
      E (28) := Bytes.Byte (Size and 16#FF#);
      E (29) := Bytes.Byte (Shift_Right (Size, 8) and 16#FF#);
      E (30) := Bytes.Byte (Shift_Right (Size, 16) and 16#FF#);
      E (31) := Bytes.Byte (Shift_Right (Size, 24));
      Put_Slot (V, C, Pos, E, Ok);
      if not Ok then
         return;
      end if;
      F := (First => First, Size => Size, Directory => (Attr and 16#10#) /= 0,
            Cur_Index => 0, Cur => First,
            Entry_Cluster => C, Entry_Slot => Pos,
            Name_Cluster => Cl, Name_Slot => Sl, Name_Slots => Lfn + 1);
   end Add_Entries;

   ------------
   -- Create --
   ------------

   procedure Create
     (V : in out Volume; Dir : File; Name : String; F : out File;
      Ok : out Boolean)
   is
   begin
      Add_Entries (V, Dir, Name, 16#20#, 0, 0, F, Ok);
      Save_Info (V, Ok);
   end Create;

   ------------
   -- Append --
   ------------

   procedure Append
     (V : in out Volume; F : in out File; Data : Bytes.Byte_Array;
      Ok : out Boolean)
   is
      Cluster_Bytes : constant Unsigned_32 := V.Per_Cluster * Block_Size;
      Done          : Natural := 0;
      New_C         : Unsigned_32;
   begin
      Ok := V.Mounted and then not F.Directory
        and then Unsigned_64 (F.Size) + Unsigned_64 (Data'Length)
                 <= Unsigned_64 (Unsigned_32'Last);
      while Ok and then Done < Data'Length loop
         declare
            Pos : constant Unsigned_32 := F.Size;
         begin
            --  The cluster Pos is in; past the chain's end, a new one.
            Seek (V, F, Pos / Cluster_Bytes, Ok);
            if not Ok then
               if Pos mod Cluster_Bytes /= 0 then
                  return;              --  a chain shorter than the size
               end if;
               if F.First = 0 or else not Valid (V, F.First) then
                  Allocate (V, 0, New_C, Ok);
                  exit when not Ok;
                  F.First := New_C;
               else
                  Seek (V, F, Pos / Cluster_Bytes - 1, Ok);
                  exit when not Ok;
                  Allocate (V, F.Cur, New_C, Ok);
                  exit when not Ok;
               end if;
               F.Cur := New_C;
               F.Cur_Index := Pos / Cluster_Bytes;
            end if;
            declare
               Blk       : constant Unsigned_32 := (Pos / Block_Size) mod V.Per_Cluster;
               In_Blk    : constant Natural := Natural (Pos mod Block_Size);
               LBA       : constant Unsigned_32 := Cluster_LBA (V, F.Cur) + Blk;
               Remaining : constant Natural := Data'Length - Done;
               From      : constant Natural := Data'First + Done;
               N         : Natural;
            begin
               if In_Blk = 0 and then Remaining >= Block_Size then
                  N := Natural'Min
                    (Remaining / Block_Size, Natural (V.Per_Cluster - Blk))
                    * Block_Size;
                  Write_Blocks (LBA, Data (From .. From + N - 1), Ok);
               else
                  if In_Blk = 0 then
                     V.Buf := (others => 0);
                  else
                     Read_Blocks (LBA, V.Buf, Ok);
                  end if;
                  N := Natural'Min (Block_Size - In_Blk, Remaining);
                  if Ok then
                     V.Buf (In_Blk .. In_Blk + N - 1) := Data (From .. From + N - 1);
                     Write_Blocks (LBA, V.Buf, Ok);
                  end if;
               end if;
               exit when not Ok;
               Done := Done + N;
               F.Size := F.Size + Unsigned_32 (N);
            end;
         end;
      end loop;
   end Append;

   ------------
   -- Finish --
   ------------

   procedure Finish (V : in out Volume; F : File; Ok : out Boolean) is
      LBA : Unsigned_32;
      I   : Natural;
   begin
      Ok := V.Mounted and then F.Entry_Cluster /= 0
        and then Valid (V, F.Entry_Cluster)
        and then F.Entry_Slot < Slots_Per_Cluster (V);
      if not Ok then
         return;
      end if;
      LBA := Slot_LBA (V, F.Entry_Cluster, F.Entry_Slot);
      I := Slot_Offset (F.Entry_Slot);
      Read_Blocks (LBA, V.Buf, Ok);
      if not Ok then
         return;
      end if;
      Put16 (V.Buf, I + 20, Shift_Right (F.First, 16));
      Put16 (V.Buf, I + 26, F.First and 16#FFFF#);
      Put32 (V.Buf, I + 28, (if F.Directory then 0 else F.Size));
      Write_Blocks (LBA, V.Buf, Ok);
      Save_Info (V, Ok);
   end Finish;

   ------------
   -- Rename --
   ------------

   procedure Rename
     (V : in out Volume; Dir : File; F : in out File; New_Name : String;
      Ok : out Boolean)
   is
      G : File;
   begin
      Add_Entries (V, Dir, New_Name, (if F.Directory then 16#10# else 16#20#),
                   F.First, (if F.Directory then 0 else F.Size), G, Ok);
      if not Ok then
         return;
      end if;
      Remove_Entries (V, F, Ok);
      if Ok then
         F := G;
      end if;
      Save_Info (V, Ok);
   end Rename;

   ------------
   -- Delete --
   ------------

   procedure Delete (V : in out Volume; F : File; Ok : out Boolean) is
   begin
      Remove_Entries (V, F, Ok);
      if Ok and then F.First /= 0 then
         Free_Chain (V, F.First, Ok);
      end if;
      Save_Info (V, Ok);
   end Delete;

   --------------------
   -- Make_Directory --
   --------------------

   procedure Make_Directory
     (V : in out Volume; Parent : File; Name : String; D : out File;
      Ok : out Boolean)
   is
      C : Unsigned_32;
      E : Bytes.Byte_Array (0 .. 31);

      procedure Dot_Entry (Dots : Natural; Target : Unsigned_32) is
      begin
         E := (others => 16#20#);
         E (11 .. 31) := (others => 0);
         for K in 0 .. Dots - 1 loop
            E (K) := Character'Pos ('.');
         end loop;
         E (11) := 16#10#;
         E (20) := Bytes.Byte (Shift_Right (Target, 16) and 16#FF#);
         E (21) := Bytes.Byte (Shift_Right (Target, 24) and 16#FF#);
         E (26) := Bytes.Byte (Target and 16#FF#);
         E (27) := Bytes.Byte (Shift_Right (Target, 8) and 16#FF#);
      end Dot_Entry;
   begin
      D := Root (V);
      Ok := V.Mounted and then Parent.Directory;
      if not Ok then
         return;
      end if;
      Allocate (V, 0, C, Ok);
      if Ok then
         Zero_Cluster (V, C, Ok);
      end if;
      if Ok then
         Dot_Entry (1, C);
         Put_Slot (V, C, 0, E, Ok);
      end if;
      if Ok then
         Dot_Entry (2, (if Parent.First = V.Root_Cluster then 0 else Parent.First));
         Put_Slot (V, C, 1, E, Ok);
      end if;
      if Ok then
         Add_Entries (V, Parent, Name, 16#10#, C, 0, D, Ok);
      end if;
      if not Ok and then C /= 0 then
         declare
            Ignore : Boolean;
         begin
            Free_Chain (V, C, Ignore);
         end;
      end if;
      Save_Info (V, Ok);
   end Make_Directory;

end Fat32.Writing;

using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public static class WinSmoke {
    [DllImport("user32", CharSet=CharSet.Unicode)] public static extern IntPtr FindWindow(string cls, string title);
    [DllImport("user32", CharSet=CharSet.Unicode)] static extern IntPtr FindWindowEx(IntPtr parent, IntPtr after, string cls, string title);
    [DllImport("user32")] public static extern bool ShowWindow(IntPtr w,int how);
    [DllImport("user32")] public static extern bool SetForegroundWindow(IntPtr w);
    [DllImport("user32")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32")] public static extern bool IsIconic(IntPtr w);
    [StructLayout(LayoutKind.Sequential)] public struct Rect {
        public int l,t,r,b;
        public Rect(int l,int t,int r,int b) { this.l=l; this.t=t; this.r=r; this.b=b; }
        public bool Contains(Rect a) { return a.l<a.r && a.t<a.b && l<=a.l && t<=a.t && r>=a.r && b>=a.b; }
        public override string ToString() { return String.Format("{0},{1},{2},{3}",l,t,r,b); }
    }
    [StructLayout(LayoutKind.Sequential)] struct Point { public int x,y; public Point(int x,int y){this.x=x;this.y=y;} }
    [StructLayout(LayoutKind.Sequential)] struct Mon { public int size; public Rect monitor,work; public uint flags; }
    [DllImport("user32")] static extern IntPtr MonitorFromWindow(IntPtr w,uint flags);
    [DllImport("user32", EntryPoint="GetMonitorInfoW")] static extern bool MonitorInfo(IntPtr mon,ref Mon info);
    [DllImport("user32")] static extern bool SetWindowPos(IntPtr w,IntPtr after,int x,int y,int cx,int cy,uint flags);
    [DllImport("user32")] static extern bool GetClientRect(IntPtr w,out Rect r);
    [DllImport("user32")] static extern bool ClientToScreen(IntPtr w,ref Point p);
    [DllImport("user32")] static extern IntPtr WindowFromPoint(Point p);
    [DllImport("user32")] static extern bool IsWindow(IntPtr w);
    [DllImport("user32")] static extern uint GetWindowThreadProcessId(IntPtr w, out uint pid);
    [DllImport("user32", EntryPoint="SendMessageTimeoutW")] static extern IntPtr GetFormat(IntPtr w,uint msg,IntPtr wp,out Rect rect,uint flags,uint timeout,out IntPtr result);
    [DllImport("user32")] static extern bool GetWindowRect(IntPtr w,out Rect r);
    [DllImport("user32", CharSet=CharSet.Unicode)] static extern IntPtr CreateWindowEx(int ex,string cls,string title,uint style,int x,int y,int width,int height,IntPtr parent,IntPtr menu,IntPtr instance,IntPtr param);
    [DllImport("user32",SetLastError=true)] static extern bool DestroyWindow(IntPtr w);
    public static int CoverDestroyed { get; private set; } = -1;
    static Mon Monitor(IntPtr w) {
        var info=new Mon {size=Marshal.SizeOf(typeof(Mon))};
        if(!MonitorInfo(MonitorFromWindow(w,2),ref info)) throw new Exception("monitor_query");
        return info;
    }
    public static Rect Fit(Rect r, Rect work) {
        int width=Math.Min(r.r-r.l,work.r-work.l), height=Math.Min(r.b-r.t,work.b-work.t);
        int x=Math.Max(work.l,Math.Min(r.l,work.r-width)), y=Math.Max(work.t,Math.Min(r.t,work.b-height));
        return new Rect(x,y,x+width,y+height);
    }
    public static void FitWindow(IntPtr w) {
        Rect work=Monitor(w).work, r;
        if(!GetWindowRect(w,out r)) throw new Exception("window_rect");
        if(work.Contains(r)) return;
        Rect dest=Fit(r,work);
        // SWP_NOZORDER | SWP_NOACTIVATE. Do not topmost the chat or move any other window.
        if(!SetWindowPos(w,IntPtr.Zero,dest.l,dest.t,dest.r-dest.l,dest.b-dest.t,0x14) ||
            !GetWindowRect(w,out r) || !work.Contains(r)) throw new Exception("window_fit work="+work+" window="+r);
    }
    static bool FormatBounds(IntPtr edit,out Rect format,out Rect screen) {
        screen=new Rect(); IntPtr ignored;
        if(GetFormat(edit,0xB2,IntPtr.Zero,out format,2,1500,out ignored)==IntPtr.Zero) return false; // EM_GETRECT
        Point a=new Point(format.l,format.t), b=new Point(format.r,format.b);
        if(!ClientToScreen(edit,ref a) || !ClientToScreen(edit,ref b)) return false;
        screen=new Rect(a.x,a.y,b.x,b.y); return true;
    }
    // One synchronous managed call owns the entire native lifetime, including on exceptions.
    public static void WithCover(IntPtr edit, Action covered) {
        Rect format,r; if (!FormatBounds(edit,out format,out r)) throw new Exception("cover_edit_rect");
        // A narrow nonactivating topmost window between the five hit-test points.
        IntPtr w=CreateWindowEx(0x08000008,"STATIC","",0x90000004u,r.l+(r.r-r.l)/3,r.t+15,7,23,IntPtr.Zero,IntPtr.Zero,IntPtr.Zero,IntPtr.Zero);
        if(w==IntPtr.Zero) throw new Exception("cover_create");
        CoverDestroyed=0;
        try {
            Rect cover;
            if(!IsWindowVisible(w) || !GetWindowRect(w,out cover) || !r.Contains(cover)) throw new Exception("cover_placement");
            covered();
        } finally {
            bool destroyed=DestroyWindow(w);
            int error=destroyed ? 0 : Marshal.GetLastWin32Error();
            bool exists=IsWindow(w); // On the creating OS thread, immediately after DestroyWindow.
            if(!destroyed || exists) throw new Exception("cover_destroy error="+error+" exists="+exists);
            CoverDestroyed=1;
        }
    }
    public static void ShowBody(IntPtr edit,string text) {
        int offset=Read(edit).IndexOf(text,StringComparison.Ordinal); if(offset<0) throw new Exception("Missing body");
        IntPtr line,r; if(Msg(edit,0xC9,(IntPtr)offset,IntPtr.Zero,2,1500,out line)==IntPtr.Zero) throw new Exception("No native body line");
        int delta=line.ToInt32()-2-Number(edit,0xCE).ToInt32();
        if(Msg(edit,0xB6,IntPtr.Zero,(IntPtr)delta,2,1500,out r)==IntPtr.Zero)throw new Exception("Cannot scroll to body");
    }
    // Independent black-box probe: only standard EDIT messages, no receipt/client hooks.
    public class BodyProbe {
        public bool foreground, restored, onMonitor, hit, full, ready;
        public int first=-1, line=-1, x=-1, y=-1, endX=-1, endY=-1, nextY=-1;
        public Rect format, screen, monitor;
        public override string ToString() {
            return $"foreground={foreground} restored={restored} first={first} line={line} start={x},{y} end={endX},{endY} nextY={nextY} format={format} screen={screen} monitor={monitor} onMonitor={onMonitor} hit={hit} full={full}";
        }
    }
    public static bool FullBody(Rect f,int x,int y,int endX,int endY,int nextY) {
        return x>=f.l && x<f.r && endX>=f.l && endX<f.r && y>=f.t && y<=endY && endY<nextY && nextY<=f.b;
    }
    static int Query(IntPtr w,uint msg,int index) {
        IntPtr result;
        return Msg(w,msg,(IntPtr)index,IntPtr.Zero,2,1500,out result)==IntPtr.Zero ? -1 : unchecked((int)result.ToInt64());
    }
    static bool Position(IntPtr edit,int index,out int x,out int y) {
        int n=Query(edit,0xD6,index); // EM_POSFROMCHAR: signed client coordinates in two WORDs.
        x=unchecked((short)n); y=unchecked((short)(n>>16)); return n!=-1;
    }
    public static BodyProbe Probe(IntPtr top,IntPtr edit,uint pid,string text) {
        var p=new BodyProbe();
        if(!Owned(top,pid) || !Owned(edit,pid)) return p;
        p.foreground=GetForegroundWindow()==top;
        p.restored=!IsIconic(top) && IsWindowVisible(top) && IsWindowVisible(edit);
        p.monitor=Monitor(top).monitor;
        Rect client;
        if(!GetClientRect(edit,out client) || !FormatBounds(edit,out p.format,out p.screen)) return p;
        p.onMonitor=p.monitor.Contains(p.screen);
        // Both fixture transcripts end each body with CRLF CRLF; offsets are UTF-16 code units.
        int start=Read(edit).IndexOf(text+"\r\n\r\n",StringComparison.Ordinal);
        if(start<0) return p;
        int end=start+text.Length, unused;
        p.first=Query(edit,0xCE,0); p.line=Query(edit,0xC9,start);
        if(!Position(edit,start,out p.x,out p.y) || !Position(edit,end,out p.endX,out p.endY) ||
            !Position(edit,end+2,out unused,out p.nextY)) return p;
        p.full=p.first>=0 && p.line>=p.first && client.Contains(p.format) && FullBody(p.format,p.x,p.y,p.endX,p.endY,p.nextY);
        var firstPixel=new Point(p.x,p.y); var lastPixel=new Point(Math.Max(p.format.l,p.endX-1),p.nextY-1);
        p.hit=ClientToScreen(edit,ref firstPixel) && ClientToScreen(edit,ref lastPixel) &&
              WindowFromPoint(firstPixel)==edit && WindowFromPoint(lastPixel)==edit;
        p.ready=p.foreground && p.restored && p.onMonitor && p.full && p.hit;
        return p;
    }
    [DllImport("user32")] static extern IntPtr GetParent(IntPtr w);
    [DllImport("user32")] static extern int GetDlgCtrlID(IntPtr w);
    [DllImport("user32")] public static extern IntPtr GetDlgItem(IntPtr w,int id);
    [DllImport("user32", CharSet=CharSet.Unicode)] static extern bool PostMessage(IntPtr w,uint msg,IntPtr wp,IntPtr lp);
    [DllImport("user32",CharSet=CharSet.Unicode)] static extern int GetClassName(IntPtr w,StringBuilder name,int n);
    public static void AsyncClick(IntPtr w) { if(w==IntPtr.Zero || !PostMessage(w,0xF5,IntPtr.Zero,IntPtr.Zero)) throw new Exception("post_click"); }
    public static List<IntPtr> VisibleOrder(IntPtr parent,string cls) {
        var all=Children(parent,cls);all.RemoveAll(w=>!IsWindowVisible(w));all.Sort((a,b)=>{Rect ra,rb;GetWindowRect(a,out ra);GetWindowRect(b,out rb);return ra.t==rb.t?ra.l.CompareTo(rb.l):ra.t.CompareTo(rb.t);});return all;
    }
    static void SelectionChanged(IntPtr w) { IntPtr r; Msg(GetParent(w),0x111,(IntPtr)((GetDlgCtrlID(w)&65535)|(1<<16)),w,2,2000,out r); }
    public static bool Pick(IntPtr parent,string cls,string prefix) {
        bool list=cls=="ListBox";
        foreach(var c in VisibleOrder(parent,cls)) {
            if(!IsWindowEnabled(c)) continue;
            IntPtr i,r; if(Set(c,list?0x18Fu:0x14Cu,(IntPtr)(-1),prefix,2,1500,out i)==IntPtr.Zero || i.ToInt64()<0) continue;
            if(Msg(c,list?0x186u:0x14Eu,i,IntPtr.Zero,2,1500,out r)!=IntPtr.Zero && r==i){SelectionChanged(c);return true;}
        }return false;
    }
    public static bool MultiPick(IntPtr parent,string prefix,bool selected){
        foreach(var c in VisibleOrder(parent,"ListBox")){IntPtr i,r;if(Set(c,0x18F,(IntPtr)(-1),prefix,2,1500,out i)!=IntPtr.Zero && i.ToInt64()>=0 && Msg(c,0x185,(IntPtr)(selected?1:0),i,2,1500,out r)!=IntPtr.Zero && r.ToInt64()!=-1) return true;}return false;
    }
    [DllImport("user32", EntryPoint="GetWindowLongW", SetLastError=true)] static extern int WindowLong(IntPtr w,int index);
    [DllImport("user32")] static extern IntPtr GetWindow(IntPtr w,uint cmd);
    [DllImport("user32")] static extern bool IsChild(IntPtr parent,IntPtr w);
    public sealed class ControlInfo {
        public long hwnd,parent;
        public string cls;
        public int id,limit=-1,mask=-1;
        public bool owned,visible,enabled,ownerOwned,addressSet;
        public uint style;
    }
    static string ClassOf(IntPtr w) {
        var b=new StringBuilder(128); GetClassName(w,b,b.Capacity); return b.ToString();
    }
    // Revalidate at the write boundary; discovery can span multiple polls.
    public static void SetFormText(IntPtr root,IntPtr w,uint pid,int limit,bool password,string value) {
        if(!Owned(root,pid) || !Owned(w,pid) || !IsWindowVisible(root) || !IsWindowEnabled(root) ||
           !IsChild(root,w) || !IsWindowVisible(w) || !IsWindowEnabled(w) ||
           !ClassOf(w).Equals("Edit",StringComparison.OrdinalIgnoreCase)) throw new Exception("form_edit_changed");
        uint style=unchecked((uint)WindowLong(w,-16)); int mask=Query(w,0xD2,0);
        if(style==0 || (style&0x804)!=0 || (password ? mask<=0 : mask!=0 || (style&0x20)!=0) ||
           (limit>0 && (GetParent(w)!=root || Query(w,0xD5,0)!=limit))) throw new Exception("form_edit_role_changed");
        IntPtr r;
        if(Set(w,12,IntPtr.Zero,value,2,1500,out r)==IntPtr.Zero || r==IntPtr.Zero) throw new Exception("form_edit_write_failed");
    }
    // Snapshot only topology and non-text properties. No WM_GETTEXT, UIA Name or Value.
    public static List<ControlInfo> FormControls(IntPtr root,uint pid,bool login) {
        var rows=new List<ControlInfo>(); var todo=new Queue<IntPtr>();
        var seen=new HashSet<IntPtr>(); todo.Enqueue(root);
        while(todo.Count>0) {
            var w=todo.Dequeue(); if(!seen.Add(w)) continue;
            var c=new ControlInfo { hwnd=w.ToInt64(), cls="Other", owned=Owned(w,pid) }; rows.Add(c);
            if(!c.owned || (w!=root && !IsChild(root,w))) { c.owned=false; continue; }
            IntPtr parent=w==root ? GetWindow(w,4) : GetParent(w); // GW_OWNER for the top-level dialog
            c.parent=parent.ToInt64(); c.ownerOwned=w==root && Owned(parent,pid);
            c.cls=ClassOf(w); c.id=w==root ? 0 : GetDlgCtrlID(w);
            c.visible=IsWindowVisible(w); c.enabled=IsWindowEnabled(w);
            c.style=unchecked((uint)WindowLong(w,-16)); // GWL_STYLE is 32-bit on both targets
            if(login && w!=root && c.cls.Equals("Edit",StringComparison.OrdinalIgnoreCase)) {
                c.limit=Query(w,0xD5,0); // EM_GETLIMITTEXT, not the length of the entered text
                int ch=Query(w,0xD2,0); c.mask=ch<0 ? -1 : ch==0 ? 0 : 1;
            }
            if(!login || w==root) foreach(var child in Children(w,null)) todo.Enqueue(child);
        }
        if(login) {
            // App::start loads the saved address after building/binding the UI. Only inspect
            // presence after the masked password and nickname are positively identified.
            var edits=rows.FindAll(c=>c.parent==root.ToInt64() && c.owned && c.visible && c.enabled &&
                c.cls.Equals("Edit",StringComparison.OrdinalIgnoreCase));
            var plain=edits.FindAll(c=>c.mask==0 && (c.style&0x20)==0);
            var address=plain.FindAll(c=>c.limit>0 && c.limit!=24);
            if(edits.Count==3 && edits.Exists(c=>c.mask==1 && c.limit==128) && plain.Count==2 &&
               plain.Exists(c=>c.limit==24) && address.Count==1)
                address[0].addressSet=Query(new IntPtr(address[0].hwnd),0x0e,0)>0; // WM_GETTEXTLENGTH as one bit
        }
        return rows;
    }
    // CB_* return item indices, not HWNDs. Never feed a pointer-sized CB_ERR
    // (including 0x00000000ffffffff) back to CB_SETCURSEL as an item.
    public static bool ValidPickerIndex(long index,int count) { return index>=0 && index<count; }
    public static bool PickerReadback(long found,int current,string actual,string expected) {
        return found>=0 && current==found && String.Equals(actual,expected,StringComparison.Ordinal);
    }
    static bool EligiblePicker(IntPtr parent,IntPtr w,uint pid) {
        return Owned(parent,pid) && Owned(w,pid) && GetParent(w)==parent && IsWindowVisible(w) &&
               IsWindowEnabled(w) && ClassOf(w).Equals("ComboBox",StringComparison.OrdinalIgnoreCase);
    }
    static long MessageIndex(IntPtr w,string label) {
        IntPtr raw;
        if(Set(w,0x158,(IntPtr)(-1),label,2,1500,out raw)==IntPtr.Zero) // CB_FINDSTRINGEXACT
            throw new Exception("message_picker_lookup_unreadable");
        return raw.ToInt64();
    }
    public static bool MessageSelected(IntPtr parent,IntPtr w,uint pid,string label) {
        if(!EligiblePicker(parent,w,pid)) return false;
        long found=MessageIndex(w,label);
        return ValidPickerIndex(found,Query(w,0x146,0)) && // CB_GETCOUNT
               PickerReadback(found,Query(w,0x147,0),Read(w),label); // CB_GETCURSEL + bounded WM_GETTEXT
    }
    public static IntPtr SelectMessage(IntPtr parent,uint pid,string label,out int wideMisses) {
        wideMisses=0;
        if(!Owned(parent,pid)) throw new Exception("message_picker_wrong_owner");
        IntPtr picker=IntPtr.Zero;
        foreach(var c in Children(parent,"ComboBox")) {
            if(!EligiblePicker(parent,c,pid)) continue;
            long found=MessageIndex(c,label);
            if(found==UInt32.MaxValue) wideMisses++;
            if(!ValidPickerIndex(found,Query(c,0x146,0))) continue;
            if(picker!=IntPtr.Zero) throw new Exception("message_picker_ambiguous");
            picker=c;
        }
        if(!EligiblePicker(parent,picker,pid)) throw new Exception("message_picker_absent");
        long index=MessageIndex(picker,label); IntPtr chosen;
        if(!ValidPickerIndex(index,Query(picker,0x146,0)) ||
           Msg(picker,0x14E,(IntPtr)index,IntPtr.Zero,2,1500,out chosen)==IntPtr.Zero ||
           chosen.ToInt64()!=index || !MessageSelected(parent,picker,pid,label))
            throw new Exception("message_picker_readback_failed");
        return picker;
    }
    // Transcript::render emits one header and CRLF CRLF after each body. A
    // matching substring in activity details or a different body is not proof.
    public static bool InspectorBody(string transcript,string body) {
        int end=transcript.IndexOf("\r\n",StringComparison.Ordinal);
        return end>0 && String.Equals(transcript.Substring(end+2),body+"\r\n\r\n",StringComparison.Ordinal);
    }
    [DllImport("user32")] public static extern bool IsWindowEnabled(IntPtr w);
    [DllImport("user32")] public static extern bool IsWindowVisible(IntPtr w);
    [DllImport("user32", CharSet=CharSet.Unicode, EntryPoint="SendMessageTimeoutW")] static extern IntPtr Msg(IntPtr w, uint m, IntPtr wp, IntPtr lp, uint flags, uint timeout, out IntPtr result);
    [DllImport("user32", CharSet=CharSet.Unicode, EntryPoint="SendMessageTimeoutW")] static extern IntPtr Get(IntPtr w, uint m, IntPtr wp, StringBuilder text, uint flags, uint timeout, out IntPtr result);
    [DllImport("user32", CharSet=CharSet.Unicode, EntryPoint="SendMessageTimeoutW")] static extern IntPtr Set(IntPtr w, uint m, IntPtr wp, string text, uint flags, uint timeout, out IntPtr result);
    public static bool Owned(IntPtr w,uint pid) {
        uint owner; return w!=IntPtr.Zero && GetWindowThreadProcessId(w,out owner)!=0 && owner==pid;
    }
    public static IntPtr ByTitle(string title,uint pid) {
        IntPtr w=FindWindow(null,title); return Owned(w,pid) ? w : IntPtr.Zero;
    }
    public static List<IntPtr> Children(IntPtr parent, string cls) {
        var list = new List<IntPtr>(); IntPtr w = IntPtr.Zero;
        while ((w = FindWindowEx(parent,w,cls,null)) != IntPtr.Zero) list.Add(w);
        return list;
    }
    public static IntPtr Number(IntPtr w, uint msg) {
        IntPtr result;
        if(w==IntPtr.Zero || Msg(w,msg,IntPtr.Zero,IntPtr.Zero,2,1500,out result)==IntPtr.Zero)
            throw new Exception("unreadable_native_control");
        return result;
    }
    public static void Text(IntPtr w, string text) {
        IntPtr r; if (Set(w,12,IntPtr.Zero,text,2,1500,out r)==IntPtr.Zero) throw new Exception("WM_SETTEXT timed out");
    }
    public static string Read(IntPtr w) {
        var buf=new StringBuilder(8192); IntPtr r;
        if(w==IntPtr.Zero || Get(w,13,(IntPtr)buf.Capacity,buf,2,1500,out r)==IntPtr.Zero)
            throw new Exception("unreadable_native_control");
        return buf.ToString();
    }
}

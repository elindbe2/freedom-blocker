// Minimal stand-ins for the WinForms/System.Drawing members FreedomBlocker.ps1 uses, so the
// window code can be built and its buttons clicked on any OS (see GuiSmoke.Tests.ps1).
// Only what the script touches is here: a member the script uses but this file lacks makes
// the test fail, which is the point.
using System;
using System.Collections;
using System.Collections.Generic;

namespace FbStub {
    public class Font {
        public Font(string family, float size) { }
        public Font(string family, float size, FontStyle style) { }
    }
    public enum FontStyle { Regular, Bold }

    public class ControlCollection : List<Control> { }

    public class Control {
        public string Text { get; set; }
        public System.Drawing.Point Location { get; set; }
        public System.Drawing.Size Size { get; set; }
        public bool AutoSize { get; set; }
        public Font Font { get; set; }
        public System.Drawing.Color ForeColor { get; set; }
        public bool Enabled { get; set; } = true;
        public object Tag { get; set; }
        public string BorderStyle { get; set; }
        public string Cursor { get; set; }
        public ControlCollection Controls { get; } = new ControlCollection();
        public bool Focus() { return true; }
    }
    public class Label : Control { }
    public class TextBox : Control {
        public bool Multiline { get; set; }
        public string ScrollBars { get; set; }
        public bool AcceptsReturn { get; set; }
    }
    public class Button : Control {
        public event EventHandler Click;
        public void PerformClick() { if (Enabled && Click != null) Click(this, EventArgs.Empty); }
    }
    public class CheckBox : Control { public bool Checked { get; set; } }
    public class NumericUpDown : Control {
        public decimal Minimum { get; set; }
        public decimal Maximum { get; set; } = 100;
        public decimal Increment { get; set; } = 1;
        decimal _v;
        public decimal Value {
            get { return _v; }
            set { if (value < Minimum || value > Maximum) throw new ArgumentOutOfRangeException("Value"); _v = value; }
        }
    }
    public class DateTimePicker : Control {
        public string Format { get; set; }
        public string CustomFormat { get; set; }
        public bool ShowUpDown { get; set; }
        public DateTime Value { get; set; } = DateTime.Now;
    }

    public class ObjectCollection : IEnumerable {
        internal readonly List<object> items = new List<object>();
        internal readonly List<bool> checks = new List<bool>();
        internal ListBox owner;
        public int Count { get { return items.Count; } }
        public object this[int i] { get { return items[i]; } }
        public int Add(object item) { return Add(item, false); }
        public int Add(object item, bool isChecked) { items.Add(item); checks.Add(isChecked); return items.Count - 1; }
        public void Clear() { items.Clear(); checks.Clear(); owner.ResetSelection(); }
        public IEnumerator GetEnumerator() { return items.GetEnumerator(); }
    }
    public class ListBox : Control {
        public ObjectCollection Items { get; }
        public ListBox() { Items = new ObjectCollection { owner = this }; }
        public event EventHandler SelectedIndexChanged;
        int _sel = -1;
        internal void ResetSelection() { _sel = -1; }
        public int SelectedIndex {
            get { return _sel; }
            set {
                if (value < -1 || value >= Items.Count) throw new ArgumentOutOfRangeException("SelectedIndex");
                if (value == _sel) return;
                _sel = value;
                if (SelectedIndexChanged != null) SelectedIndexChanged(this, EventArgs.Empty);
            }
        }
        public void ClearSelected() { SelectedIndex = -1; }
    }
    public class CheckedListBox : ListBox {
        public bool CheckOnClick { get; set; }
        public bool GetItemChecked(int i) { return Items.checks[i]; }
        public void SetItemChecked(int i, bool v) { Items.checks[i] = v; }
    }

    public class TabPage : Control { public TabPage() { } public TabPage(string t) { Text = t; } }
    public class TabPageCollection {
        readonly List<TabPage> pages = new List<TabPage>();
        public int Count { get { return pages.Count; } }
        public void AddRange(TabPage[] items) { pages.AddRange(items); }   // same signature as WinForms
    }
    public class TabControl : Control { public TabPageCollection TabPages { get; } = new TabPageCollection(); }

    public class Form : Control {
        public System.Drawing.Size ClientSize { get; set; }
        public string StartPosition { get; set; }
        public string FormBorderStyle { get; set; }
        public bool MaximizeBox { get; set; }
        public bool TopMost { get; set; }
        public event EventHandler Shown;
        public void Activate() { }
        public string ShowDialog() { if (Shown != null) Shown(this, EventArgs.Empty); return "Cancel"; }
    }

    public class Timer {
        public int Interval { get; set; }
        public event EventHandler Tick;
        public void Start() { }
        public void Stop() { }
        public void FireTick() { if (Tick != null) Tick(this, EventArgs.Empty); }
    }

    public static class MessageBox {
        public static List<string> Shown = new List<string>();
        public static string NextAnswer = "OK";
        public static string Show(string text, string caption) { return Show(text, caption, "OK", "None"); }
        public static string Show(string text, string caption, string buttons, string icon) {
            Shown.Add(icon + ": " + text);
            Console.WriteLine("[MessageBox " + icon + "] " + text.Replace("\n", " | "));
            return buttons == "OK" ? "OK" : NextAnswer;
        }
    }
    public static class Clipboard {
        public static string Text;
        public static void SetText(string t) { Text = t; }
    }
    public static class Application { public static void EnableVisualStyles() { } }
    public static class Cursors { public static string WaitCursor = "wait"; public static string Default = "default"; }
}

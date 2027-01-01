// Synthetic parsehtml(TextHtml, UTF_8) cases checked against libhtml/build.c.
const h = @import("htmlitems.zig");
const t = @import("std").testing;

test "libhtml form lists, image controls and input defaults" {
    var doc = try h.parsehtml(t.allocator, "<base href=foo target=_parent><form id=id name=A method=PoSt action='a b' target=_blank>" ++
        "<input><input type=submit><input type=reset><input type=checkbox name=c checked>" ++
        "<input type=hidden name=h value=v><input type=image src=z align=left width=4 border=2>" ++
        "<input type=button><button>Hi</button></form><form id=b><input type=file></form>", "source", .utf8);
    defer doc.deinit();

    const second = doc.forms.?;
    try t.expectEqual(2, second.formid);
    try t.expectEqualStrings("b", second.name.?);
    try t.expectEqualStrings("foo", second.action);
    try t.expectEqual(2, second.target);
    try t.expectEqual(.get, second.method);
    try t.expectEqual(.file, second.fields.?.ftype);
    try t.expectEqual(20, second.fields.?.size);
    const first = second.next.?;
    try t.expectEqual(1, first.formid);
    try t.expectEqualStrings("A", first.name.?);
    try t.expectEqualStrings("ab", first.action);
    try t.expectEqual(3, first.target);
    try t.expectEqual(.post, first.method);
    try t.expectEqual(7, first.nfields);

    var field = first.fields;
    var item = doc.items;
    try t.expectEqual(h.IFbrk | h.IFwrap, item.?.state);
    const types = [_]h.FieldType{ .text, .submit, .reset, .checkbox, .hidden, .image, .button };
    for (types, 1..) |kind, id| {
        const f = field.?;
        try t.expect(f.form == first);
        try t.expect(f == item.?.data.formfield);
        try t.expectEqual(kind, f.ftype);
        try t.expectEqual(id, f.fieldid);
        try t.expectEqual(1000, f.maxlength);
        try t.expectEqual(-1, f.ctlid);
        switch (kind) {
            .text => try t.expectEqual(20, f.size),
            .submit => {
                try t.expectEqualStrings("_no_name_submit_", f.name.?);
                try t.expectEqualStrings("Submit", f.value.?);
            },
            .reset => try t.expectEqualStrings("Reset", f.value.?),
            .checkbox => {
                try t.expectEqual(h.FFchecked, f.flags);
                try t.expectEqualStrings("1", f.value.?);
            },
            .hidden => try t.expectEqualStrings("v", f.value.?),
            .image => {
                const img = f.image.?;
                try t.expect(img == doc.images.?);
                try t.expectEqualStrings("z", img.imsrc);
                try t.expectEqualStrings("Submit", img.altrep.?);
                try t.expectEqual(.left, img.alignment);
                try t.expectEqual(4, img.imwidth);
                try t.expectEqual(0, img.border);
            },
            .button => try t.expectEqualStrings(" ", f.value.?),
            else => unreachable,
        }
        field = f.next;
        item = item.?.next;
    }
    try t.expect(field == null);
    try t.expectEqualStrings("Hi", item.?.data.text.s);
    try t.expect(item.?.next.?.data.formfield == second.fields.?);
    try t.expectEqual(h.IFbrk | h.IFbrksp | h.IFwrap, item.?.next.?.state);
}

test "libhtml select and textarea consume adjacent text without swallowing markup" {
    var doc = try h.parsehtml(t.allocator, "<form><select name=x multiple size=3>discard<option selected>  x  &amp; y  \n" ++
        "<option value='v'>\n b\n c </option> <option></select>" ++
        "<textarea name=t>\n ab  c\n xy\n</textarea><textarea></textarea></form>", "", .utf8);
    defer doc.deinit();
    const select = doc.forms.?.fields.?;
    try t.expectEqual(.select, select.ftype);
    try t.expectEqual(h.FFmultiple, select.flags);
    try t.expectEqual(3, select.size);
    const first = select.options.?;
    try t.expectEqual(1, first.selected);
    try t.expectEqualStrings("x  & y", first.display.?);
    try t.expectEqualStrings("x  & y", first.value.?);
    const second = first.next.?;
    try t.expectEqual(0, second.selected);
    try t.expectEqualStrings("b\n c", second.display.?);
    try t.expectEqualStrings("v", second.value.?);
    try t.expect(second.next.?.value == null);
    try t.expectEqualStrings(" ", doc.items.?.next.?.data.text.s);
    const text = select.next.?;
    try t.expectEqual(.textarea, text.ftype);
    try t.expectEqual(3, text.rows);
    try t.expectEqual(50, text.cols);
    try t.expectEqualStrings("ab  c\n xy", text.value.?);
    try t.expect(text.next.?.value == null);
}

test "libhtml numeric control flags and explicit dimensions" {
    var doc = try h.parsehtml(t.allocator, "<form action=' q &amp; x '><input type=password name=user size=8 maxlength=16>" ++
        "<select multiple=0><option selected=1 value=y> Yes </option><option selected=selected>No</option></select>" ++
        "<textarea rows=0 cols=5> a <!-- --> b &amp; c </textarea></form>", "", .utf8);
    defer doc.deinit();
    try t.expectEqualStrings("q&x", doc.forms.?.action);
    const first = doc.forms.?.fields.?;
    try t.expectEqual(.password, first.ftype);
    try t.expectEqual(8, first.size);
    try t.expectEqual(16, first.maxlength);
    const select = first.next.?;
    try t.expectEqual(0, select.flags);
    try t.expectEqual(1, select.options.?.selected);
    try t.expectEqual(0, select.options.?.next.?.selected);
    const text = select.next.?;
    try t.expectEqual(0, text.rows);
    try t.expectEqual(5, text.cols);
    try t.expectEqualStrings("a  b & c", text.value.?);
}

test "libhtml malformed controls retain field IDs without display items" {
    var doc = try h.parsehtml(t.allocator, "<input><form><input type=checkbox><input type=radio name=a><input type=image>" ++
        "<input type=radio name=b value=v checked><input type=hidden>tail</form>", "", .utf8);
    defer doc.deinit();
    try t.expectEqual(5, doc.forms.?.nfields);
    try t.expectEqual(.checkbox, doc.forms.?.fields.?.ftype);
    try t.expectEqual(4, doc.items.?.data.formfield.fieldid);
    try t.expectEqual(5, doc.items.?.next.?.data.formfield.fieldid);
    try t.expectEqualStrings("tail", doc.items.?.next.?.next.?.data.text.s);
    try t.expect(doc.images == null);
}

test "libhtml incomplete forms retain reverse field and option order" {
    var doc = try h.parsehtml(t.allocator, "<form>one<input name=t><input name=z><select><option>1<option>2", "", .utf8);
    defer doc.deinit();
    const field = doc.forms.?.fields.?;
    try t.expectEqual(3, field.fieldid);
    try t.expectEqualStrings("z", field.next.?.name.?);
    try t.expectEqualStrings("2", field.options.?.display.?);
    try t.expectEqualStrings("1", field.options.?.next.?.display.?);
}

test "libhtml isindex synthesizes its own search field" {
    var doc = try h.parsehtml(t.allocator, "<isindex>tail", "source", .utf8);
    defer doc.deinit();
    try t.expectEqualStrings("Index search terms:", doc.items.?.data.text.s);
    const field = doc.items.?.next.?.data.formfield;
    try t.expect(field == doc.forms.?.fields.?);
    try t.expectEqualStrings("_ISINDEX_", field.name.?);
    try t.expectEqual(50, field.size);
    try t.expectEqualStrings("source", field.form.action);
    try t.expectEqual(h.IFbrk | h.IFbrksp | h.IFwrap, doc.items.?.next.?.next.?.state);
}

test "libhtml leading NUL in an attribute is distinct from an absent or empty value" {
    var doc = try h.parsehtml(t.allocator, "<form><input type=checkbox name='&#0;'><input type=submit value='&#0;'>" ++
        "<input type=radio name=a value='&#0;'><select><option value='&#0;'>abc</select>" ++
        "<input type=checkbox name=''><input type=submit value=''><input type=radio name=a value=''>" ++
        "<select><option value=''>abc</select><input type=image src='&#0;'></form>", "", .utf8);
    defer doc.deinit();
    const first = doc.forms.?.fields.?;
    try t.expectEqualStrings("", first.name.?);
    try t.expectEqualStrings("1", first.value.?);
    try t.expectEqualStrings("", first.next.?.value.?);
    try t.expectEqualStrings("", first.next.?.next.?.value.?);
    const select = first.next.?.next.?.next.?;
    try t.expectEqualStrings("", select.options.?.value.?);
    const checkbox = select.next.?;
    const submit = checkbox.next.?;
    const radio = submit.next.?;
    try t.expect(checkbox.name == null);
    try t.expectEqualStrings("Submit", submit.value.?);
    try t.expect(radio.value == null);
    try t.expectEqualStrings("abc", radio.next.?.options.?.value.?);
    var it = doc.items;
    for ([_]usize{ 1, 2, 3, 4, 6, 8 }) |id| {
        try t.expectEqual(id, it.?.data.formfield.fieldid);
        it = it.?.next;
    }
    try t.expect(it == null);
}

test "libhtml skipped controls retain their form fields without item event metadata" {
    var doc = try h.parsehtml(t.allocator, "<form><style><input name=f onchange=a><select onclick=b><option>hi</select>" ++
        "<textarea onblur=c>text</textarea></style><input name=y onclick=d></form>", "", .utf8);
    defer doc.deinit();
    var field = doc.forms.?.fields.?;
    for (1..4) |id| {
        try t.expectEqual(id, field.fieldid);
        try t.expect(field.events == null);
        field = field.next.?;
    }
    try t.expectEqualStrings("d", field.events.?.script.?);
    try t.expect(doc.items.?.data.formfield == field and doc.items.?.next == null);
}

test "libhtml character data retains vertical tabs and form feeds at control boundaries" {
    var doc = try h.parsehtml(t.allocator, "<title> &#11;abc&#12; </title><form><select><option> &#11; a &#12; " ++
        "<option>  <option> &#12; </select><textarea> &#12; test &#11; </textarea></form>", "", .utf8);
    defer doc.deinit();
    try t.expectEqualStrings("\x0babc\x0c", doc.doctitle.?);
    const field = doc.forms.?.fields.?;
    const first = field.options.?;
    try t.expectEqualStrings("\x0b a \x0c", first.display.?);
    try t.expectEqualStrings("  ", first.next.?.display.?);
    try t.expectEqualStrings("\x0c", first.next.?.next.?.display.?);
    try t.expectEqualStrings("\x0c test \x0b", field.next.?.value.?);
}

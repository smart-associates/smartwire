using System.Data;
using System.Data.Common;

namespace SmartAssociates.SmartWire;

/// <summary>
/// A named parameter (<c>@name</c>). Only name and value matter for this
/// driver — binding is by client-side interpolation, so DbType is accepted
/// for API compatibility but the literal rendering follows the .NET value's
/// runtime type (see <see cref="SmartWireCommand.Literal"/>).
/// </summary>
public sealed class SmartWireParameter : DbParameter
{
    public SmartWireParameter() { }
    public SmartWireParameter(string name, object? value)
    { ParameterName = name; Value = value; }

    public override DbType DbType { get; set; }
    public override ParameterDirection Direction { get; set; } = ParameterDirection.Input;
    public override bool IsNullable { get; set; } = true;
    [System.Diagnostics.CodeAnalysis.AllowNull]
    public override string ParameterName { get; set; } = "";
    public override int Size { get; set; }
    [System.Diagnostics.CodeAnalysis.AllowNull]
    public override string SourceColumn { get; set; } = "";
    public override bool SourceColumnNullMapping { get; set; }
    public override object? Value { get; set; }
    public override void ResetDbType() => DbType = DbType.Object;
}

/// <summary>Parameter collection with case-insensitive @name lookup.</summary>
public sealed class SmartWireParameterCollection : DbParameterCollection
{
    private readonly List<SmartWireParameter> _list = new();

    /// <summary>Find by name; tolerates a missing or present leading '@'.</summary>
    internal SmartWireParameter? Find(string name)
    {
        string bare = name.TrimStart('@');
        return _list.FirstOrDefault(p =>
            p.ParameterName.TrimStart('@').Equals(bare, StringComparison.OrdinalIgnoreCase));
    }

    public override int Count => _list.Count;
    public override object SyncRoot => _list;

    public override int Add(object value)
    { _list.Add((SmartWireParameter)value); return _list.Count - 1; }
    public SmartWireParameter Add(SmartWireParameter p) { _list.Add(p); return p; }
    public SmartWireParameter AddWithValue(string name, object? value)
        => Add(new SmartWireParameter(name, value));

    public override void AddRange(Array values)
    { foreach (var v in values) Add(v!); }
    public override void Clear() => _list.Clear();
    public override bool Contains(object value) => _list.Contains((SmartWireParameter)value);
    public override bool Contains(string value) => Find(value) is not null;
    public override void CopyTo(Array array, int index)
        => ((System.Collections.ICollection)_list).CopyTo(array, index);
    public override System.Collections.IEnumerator GetEnumerator() => _list.GetEnumerator();
    public override int IndexOf(object value) => _list.IndexOf((SmartWireParameter)value);
    public override int IndexOf(string parameterName)
        => Find(parameterName) is { } p ? _list.IndexOf(p) : -1;
    public override void Insert(int index, object value)
        => _list.Insert(index, (SmartWireParameter)value);
    public override void Remove(object value) => _list.Remove((SmartWireParameter)value);
    public override void RemoveAt(int index) => _list.RemoveAt(index);
    public override void RemoveAt(string parameterName)
    { if (Find(parameterName) is { } p) _list.Remove(p); }
    protected override DbParameter GetParameter(int index) => _list[index];
    protected override DbParameter GetParameter(string parameterName)
        => Find(parameterName) ?? throw new SmartWireException($"no parameter named {parameterName}");
    protected override void SetParameter(int index, DbParameter value)
        => _list[index] = (SmartWireParameter)value;
    protected override void SetParameter(string parameterName, DbParameter value)
    {
        int i = IndexOf(parameterName);
        if (i >= 0) _list[i] = (SmartWireParameter)value;
        else _list.Add((SmartWireParameter)value);
    }
}

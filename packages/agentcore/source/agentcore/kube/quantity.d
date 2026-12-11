module agentcore.kube.quantity;

import std.algorithm.searching : endsWith;
import std.conv : to;
import std.math : isFinite;

/// A request is never negative, NaN or infinite; such values read as 0.
private double requestOrZero(double value) pure nothrow @nogc
{
	return value.isFinite && value > 0 ? value : 0;
}

/// CPU cores in a Kubernetes quantity such as `"500m"`, `"2"` or `"0.5"`; 0 when it is
/// unreadable, so a malformed request drops a sample rather than failing a reconcile.
double parseCpuCores(string quantity) nothrow
{
	try
	{
		if (quantity.endsWith("m"))
			return requestOrZero(quantity[0 .. $ - 1].to!double / 1000.0);
		return requestOrZero(quantity.to!double);
	}
	catch (Exception)
		return 0;
}

/// Bytes in a Kubernetes memory quantity: binary suffixes (`Ki`..`Ti`), decimal ones
/// (`K`..`T`), or a plain number; 0 when it is unreadable.
double parseMemoryBytes(string quantity) nothrow
{
	static immutable string[] suffixes = ["Ki", "Mi", "Gi", "Ti", "K", "M", "G", "T"];
	static immutable double[] factors = [1024.0, 1024.0 ^^ 2, 1024.0 ^^ 3, 1024.0 ^^ 4, 1e3, 1e6, 1e9, 1e12];
	try
	{
		foreach (i, suffix; suffixes)
		{
			if (quantity.endsWith(suffix))
				return requestOrZero(quantity[0 .. $ - suffix.length].to!double * factors[i]);
		}
		return requestOrZero(quantity.to!double);
	}
	catch (Exception)
		return 0;
}

version (unittest) import fluent.asserts;

unittest // CPU quantities read as cores whether written in millicores or cores
{
	parseCpuCores("500m").should.be.approximately(0.5, 1e-9);
	parseCpuCores("2").should.be.approximately(2.0, 1e-9);
	parseCpuCores("0.25").should.be.approximately(0.25, 1e-9);
	parseCpuCores("lots").should.equal(0);
}

unittest // memory quantities read as bytes in binary and decimal units
{
	parseMemoryBytes("512Mi").should.equal(512.0 * 1024 * 1024);
	parseMemoryBytes("2Gi").should.equal(2.0 * 1024 * 1024 * 1024);
	parseMemoryBytes("1Ti").should.equal(1024.0 ^^ 4);
	parseMemoryBytes("128K").should.equal(128_000.0);
	parseMemoryBytes("3G").should.equal(3e9);
	parseMemoryBytes("1000").should.equal(1000.0);
	parseMemoryBytes("").should.equal(0);
}

unittest // a negative, NaN or infinite quantity is not a request and reads as 0, never as a negative or poisoned counter
{
	parseCpuCores("-500m").should.equal(0);
	parseCpuCores("-2").should.equal(0);
	parseCpuCores("nan").isFinite.should.equal(true);
	parseCpuCores("inf").should.equal(0);
	parseMemoryBytes("-1Gi").should.equal(0);
	parseMemoryBytes("-512").should.equal(0);
	parseMemoryBytes("nan").isFinite.should.equal(true);
	parseMemoryBytes("infGi").should.equal(0);
}

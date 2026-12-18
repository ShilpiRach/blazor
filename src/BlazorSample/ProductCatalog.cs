namespace BlazorSample;

public static class ProductCatalog
{
    public sealed record Product(string Slug, string Name, string Description);

    private static readonly Dictionary<string, Product> Products = new(StringComparer.OrdinalIgnoreCase)
    {
        ["widget-1"] = new("widget-1", "Widget 1", "The first sample widget."),
        ["widget-2"] = new("widget-2", "Widget 2", "The second sample widget."),
    };

    public static Product? Find(string slug) => Products.GetValueOrDefault(slug);
}

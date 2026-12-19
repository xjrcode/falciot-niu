using Microsoft.AspNetCore.Mvc;
using Microsoft.AspNetCore.OData;
using Microsoft.AspNetCore.OData.Query;
using Microsoft.AspNetCore.OData.Routing.Controllers;
using Microsoft.OData.ModelBuilder;

var builder = WebApplication.CreateBuilder(args);
var model = new ODataConventionModelBuilder();
model.EntitySet<Customer>("Customers");
model.EntitySet<WideRow>("Wide");
builder.Services.AddControllers().AddOData(o => o.Select().Filter().OrderBy().Count()
    .SetMaxTop(500).AddRouteComponents("odata", model.GetEdmModel()));
var app = builder.Build();
app.MapControllers();
app.Run();

public class Customer {
    public int Id { get; set; }
    public string Number { get; set; } = "";
    public string? Name { get; set; }
    public decimal Balance { get; set; }
}

public class CustomersController : ODataController {
    [EnableQuery(PageSize = 25)]
    public IQueryable<Customer> Get() => Enumerable.Range(1, 100).Select(i => new Customer {
        Id = i, Number = i.ToString("D3"),
        Name = i == 7 ? "Cafè del Port" : i % 11 == 0 ? null : $"Client {i}",
        Balance = i * 1.25m
    }).AsQueryable();
}

public class WideController : ODataController {
    [EnableQuery(PageSize = 100)]
    public IQueryable<WideRow> Get() =>
        Enumerable.Range(1, 500).Select(i => new WideRow { Id = i }).AsQueryable();
}

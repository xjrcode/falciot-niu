FROM mcr.microsoft.com/dotnet/sdk:8.0 AS build
WORKDIR /src
COPY Demo.csproj ./
RUN dotnet restore
COPY Program.cs ./
RUN echo 'public class WideRow { public int Id {get;set;}' > WideRow.cs && \
    for n in $(seq 1 179); do printf 'public int Field%03d {get => Id * %d; set {}}\n' "$n" "$n" >> WideRow.cs; done && \
    echo '}' >> WideRow.cs && dotnet publish --no-restore -c Release -o /app
FROM mcr.microsoft.com/dotnet/aspnet:8.0
WORKDIR /app
COPY --from=build /app .
USER app
ENTRYPOINT ["dotnet","Demo.dll"]

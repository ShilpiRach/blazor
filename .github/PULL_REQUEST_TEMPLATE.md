## Purpose

Describe the change and link any related issue.

## Type of change

- [ ] Bug fix
- [ ] Feature
- [ ] Documentation
- [ ] Tests or maintenance

## Validation

- [ ] `dotnet restore BlazorSample.slnx`
- [ ] `dotnet build BlazorSample.slnx -c Release`
- [ ] `dotnet test BlazorSample.slnx -c Release`
- [ ] `scripts/verify.ps1` against the published app (and behind a proxy, for routing or header changes)
- [ ] Relevant documentation and tests updated
- [ ] No secrets, environment files, or build output included

For startup or routing changes, describe the endpoint checks performed.
For deployment changes, distinguish local validation from live Builder results.

## Breaking changes

Describe any changed endpoints, environment variables, or deployment behavior.

{{
    config(
        materialized = 'table',
        cluster_by = ['customer_tier', 'country'],
        tags = ['marketing']
    )
}}

with customers as (
    select
        customer_id,
        first_name,
        last_name,
        email,
        country,
        signup_date
    from {{ ref('stg_customers') }}
),

regions as (
    select
        country_code,
        country_name,
        sales_region
    from {{ ref('country_regions') }}
),

customer_orders as (
    select
        customer_id,
        min(order_date) as first_order_date,
        max(order_date) as most_recent_order_date,
        count(order_id) as lifetime_orders_count,
        sum(gross_order_amount) as lifetime_gross_spend,
        sum(net_order_revenue) as lifetime_net_spend
    from {{ ref('fct_orders') }}
    group by customer_id
)

select
    c.customer_id,
    c.first_name,
    c.last_name,
    c.email,
    c.country,
    coalesce(r.country_name, 'Unknown') as country_name,
    coalesce(r.sales_region, 'UNASSIGNED') as sales_region,
    c.signup_date,
    co.first_order_date,
    co.most_recent_order_date,
    cast(coalesce(co.lifetime_orders_count, 0) as int64) as lifetime_orders_count,
    cast(coalesce(co.lifetime_gross_spend, 0) as numeric) as lifetime_gross_spend,
    cast(coalesce(co.lifetime_net_spend, 0) as numeric) as lifetime_net_spend,
    {{ classify_customer_tier('coalesce(co.lifetime_net_spend, 0)', 'coalesce(co.lifetime_orders_count, 0)') }} as customer_tier
from customers as c
left join regions as r on c.country = r.country_code
left join customer_orders as co on c.customer_id = co.customer_id
